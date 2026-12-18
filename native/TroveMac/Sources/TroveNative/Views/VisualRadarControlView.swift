import AppKit
import SwiftUI

/// Preset profiles matching `VisualRadarWeights` static recipes.
enum VisualRadarPreset: String, CaseIterable, Identifiable, Sendable {
    case balanced
    case subjectFocus
    case layoutFocus
    case paletteFocus

    var id: String { rawValue }

    var weights: VisualRadarWeights {
        switch self {
        case .balanced: return .balanced
        case .subjectFocus: return .subjectFocus
        case .layoutFocus: return .layoutFocus
        case .paletteFocus: return .paletteFocus
        }
    }

    var title: String {
        switch self {
        case .balanced:
            return TroveL10n.t("visual_radar.preset.balanced", fallback: "均衡融合")
        case .subjectFocus:
            return TroveL10n.t("visual_radar.preset.subject", fallback: "重主体语义")
        case .layoutFocus:
            return TroveL10n.t("visual_radar.preset.layout", fallback: "重构图版式")
        case .paletteFocus:
            return TroveL10n.t("visual_radar.preset.palette", fallback: "重色彩搭配")
        }
    }

    var systemImage: String {
        switch self {
        case .balanced: return "slider.horizontal.3"
        case .subjectFocus: return "sparkles"
        case .layoutFocus: return "viewfinder"
        case .paletteFocus: return "paintpalette"
        }
    }

    func matches(_ w: VisualRadarWeights) -> Bool {
        let a = weights.normalized
        let b = w.normalized
        return abs(a.semantic - b.semantic) < 0.025
            && abs(a.composition - b.composition) < 0.025
            && abs(a.color - b.color) < 0.025
    }
}

/// Lightweight persistence helper for the user's preferred Multi-Dimensional Visual Radar weights.
enum VisualRadarWeightsStore {
    private static let defaultsKey = "trove.visualRadar.weights"

    static func load() -> VisualRadarWeights {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey),
              let decoded = try? JSONDecoder().decode(VisualRadarWeights.self, from: data)
        else {
            return .balanced
        }
        return decoded
    }

    static func save(_ weights: VisualRadarWeights) {
        if let data = try? JSONEncoder().encode(weights) {
            UserDefaults.standard.set(data, forKey: defaultsKey)
        }
    }
}

/// Panel mode inside `VisualRadarControlView`: 3-axis Radar vs Positive/Negative Visual Recipe (`w₁·A + w₂·B - w₃·C`).
enum VisualRadarPanelMode: String, CaseIterable, Identifiable, Sendable {
    case radar
    case recipe

    var id: String { rawValue }

    var title: String {
        switch self {
        case .radar:
            return TroveL10n.t("visual_radar.mode.radar", fallback: "多维雷达")
        case .recipe:
            return TroveL10n.t("visual_radar.mode.recipe", fallback: "视觉配方")
        }
    }
}

/// Interactive Multi-Dimensional Visual Radar & Positive/Negative Visual Recipe tuning control.
/// Fuses Subject Semantics (SigLIP 2) × Composition/Layout (FeaturePrint Rev 2) × Palette (OKLab),
/// plus Rust `TroveVecIndexHandle.recipeSearch` (`w₁·A + w₂·B - w₃·C` + text concept overlay).
/// Designed for pure-CLT macOS 15+ builds (uses `@ViewState`, grounded Inspector/Popover craft).
struct VisualRadarControlView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var semanticEngine: SemanticSearchEngine
    @ObservedObject var vision: VisionIntelligence
    @ObservedObject var aiModels: AIModelManager
    @ObservedObject private var selectionState: SelectionState
    @ObservedObject private var searchDSL: SearchDSLStore
    @ObservedObject private var recipeStore: VisualRecipeSessionStore
    @ObservedObject private var warburgStore: WarburgResonanceStore
    let itemIdx: UInt32
    let aiAllowed: Bool
    var isPopover: Bool = false
    let onSearch: (VisualRadarWeights) -> Void

    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.troveShouldPersistPreferences) private var shouldPersistPreferences

    @ViewState private var panelMode: VisualRadarPanelMode = .radar
    @ViewState private var weights: VisualRadarWeights = VisualRadarWeightsStore.load()
    @ViewState private var liveDragSearch: Bool = false
    @ViewState private var showFineSliders: Bool = false
    @ViewState private var orthogonalErasureEnabled: Bool = true
    @ViewState private var warburgPole: WarburgResonancePole = .goodNeighbors
    @ViewState private var lastLiveDragDispatchAt: TimeInterval = 0

    init(
        appState: AppState,
        semanticEngine: SemanticSearchEngine,
        vision: VisionIntelligence,
        aiModels: AIModelManager,
        itemIdx: UInt32,
        aiAllowed: Bool,
        isPopover: Bool = false,
        onSearch: @escaping (VisualRadarWeights) -> Void
    ) {
        self.appState = appState
        self.semanticEngine = semanticEngine
        self.vision = vision
        self.aiModels = aiModels
        self._selectionState = ObservedObject(wrappedValue: appState.selectionState)
        self._searchDSL = ObservedObject(wrappedValue: appState.searchDSL)
        self._recipeStore = ObservedObject(wrappedValue: appState.visualRecipe)
        self._warburgStore = ObservedObject(wrappedValue: appState.warburgResonance)
        self.itemIdx = itemIdx
        self.aiAllowed = aiAllowed
        self.isPopover = isPopover
        self.onSearch = onSearch
    }

    private var normalized: (semantic: Float, composition: Float, color: Float) {
        weights.normalized
    }

    private var semanticPct: Int {
        Int((normalized.semantic * 100).rounded())
    }

    private var compositionPct: Int {
        Int((normalized.composition * 100).rounded())
    }

    private var colorPct: Int {
        max(0, 100 - semanticPct - compositionPct)
    }

    private var isSemanticAvailable: Bool {
        aiModels.isSemanticReady && semanticEngine.indexedCount >= 2
    }

    private var isCompositionAvailable: Bool {
        vision.indexedPrintCount >= 2
    }

    private var isBalancedDefault: Bool {
        VisualRadarPreset.balanced.matches(weights)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if isPopover {
                popoverHeader
            }

            modeSwitcher

            if panelMode == .radar {
                barycentricTriangleSection
                presetGrid
                proportionBar
                if showFineSliders {
                    slidersWell
                }
                readinessHintIfNeeded
                actionRow
                warburgResonanceSection
            } else {
                recipeSection
                warburgResonanceSection
            }
        }
        .controlSize(.small)
        .onAppear {
            if aiAllowed {
                warburgStore.refresh(itemIdx: itemIdx, pole: warburgPole, appState: appState)
            }
        }
        .troveOnChange(of: itemIdx) { _, nextIdx in
            if aiAllowed {
                warburgStore.refresh(itemIdx: nextIdx, pole: warburgPole, appState: appState)
            }
        }
        .troveOnChange(of: warburgPole) { _, nextPole in
            if aiAllowed {
                warburgStore.refresh(itemIdx: itemIdx, pole: nextPole, appState: appState)
            }
        }
        .troveOnChange(of: weights) { _, next in
            if shouldPersistPreferences {
                VisualRadarWeightsStore.save(next)
            }
        }
    }

    // MARK: - Barycentric Triangle Direct-Manipulation Radar

    private var barycentricTriangleSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            VisualRadarBarycentricPad(
                weights: $weights,
                isEnabled: aiAllowed,
                semanticPct: semanticPct,
                compositionPct: compositionPct,
                colorPct: colorPct,
                onDragChanged: { nextWeights in
                    guard liveDragSearch, aiAllowed else { return }
                    let now = CFAbsoluteTimeGetCurrent()
                    if now - lastLiveDragDispatchAt >= 0.24 {
                        lastLiveDragDispatchAt = now
                        onSearch(nextWeights)
                    }
                },
                onDragEnded: { finalWeights in
                    guard liveDragSearch, aiAllowed else { return }
                    lastLiveDragDispatchAt = CFAbsoluteTimeGetCurrent()
                    onSearch(finalWeights)
                }
            )
            .frame(height: 152)

            HStack(spacing: 8) {
                Toggle(
                    TroveL10n.t("visual_radar.v100.live_drag", fallback: "拖拽实时联动"),
                    isOn: $liveDragSearch
                )
                .toggleStyle(.checkbox)
                .font(.caption2)
                .disabled(!aiAllowed)
                .help(TroveL10n.t("visual_radar.v100.live_drag_help", fallback: "在重心三角内拖动指针时自动按当前权重刷新检索结果"))

                Spacer(minLength: 4)

                Button {
                    showFineSliders.toggle()
                } label: {
                    Label(
                        showFineSliders
                            ? TroveL10n.t("visual_radar.v100.hide_sliders", fallback: "收起微调")
                            : TroveL10n.t("visual_radar.v100.show_sliders", fallback: "精确滑块"),
                        systemImage: showFineSliders ? "chevron.up" : "slider.horizontal.3"
                    )
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var modeSwitcher: some View {
        Picker(TroveL10n.t("visual_radar.mode_picker", fallback: "检索模式"), selection: $panelMode) {
            ForEach(VisualRadarPanelMode.allCases) { mode in
                Text(mode.title).tag(mode)
            }
        }
        .labelsHidden()
        .troveTabPicker()
        .accessibilityLabel(TroveL10n.t("visual_radar.mode_picker", fallback: "检索模式"))
    }

    // MARK: - Popover Header

    private var popoverHeader: some View {
        HStack(spacing: 8) {
            Label(
                panelMode == .radar
                    ? TroveL10n.t("visual_radar.title", fallback: "多维视觉雷达")
                    : TroveL10n.t("visual_recipe.title", fallback: "正负向视觉配方"),
                systemImage: panelMode == .radar ? "scope" : "plus.forwardslash.minus"
            )
            .font(.headline)
            .foregroundStyle(.primary)

            Spacer(minLength: 4)

            if panelMode == .radar && !isBalancedDefault {
                Button(TroveL10n.t("visual_radar.reset", fallback: "重置")) {
                    applyWeights(.balanced)
                }
                .buttonStyle(.plain)
                .font(.caption.weight(.medium))
                .foregroundStyle(Color.accentColor)
                .help(TroveL10n.t("visual_radar.reset_help", fallback: "恢复默认均衡权重（50% · 30% · 20%）"))
            } else if panelMode == .recipe && recipeStore.hasActiveTerms {
                Button(TroveL10n.t("visual_recipe.clear_btn", fallback: "清空"), role: .destructive) {
                    recipeStore.clear()
                }
                .buttonStyle(.plain)
                .font(.caption.weight(.medium))
                .foregroundStyle(Color.accentColor)
                .help(TroveL10n.t("visual_recipe.clear_help", fallback: "清空视觉配方中的所有参考素材与叠加词"))
            }
        }
    }

    // MARK: - 4 Preset Buttons

    private var presetGrid: some View {
        let cols = [
            GridItem(.flexible(minimum: 84), spacing: 4),
            GridItem(.flexible(minimum: 84), spacing: 4),
        ]
        return LazyVGrid(columns: cols, spacing: 4) {
            ForEach(VisualRadarPreset.allCases) { preset in
                let isSelected = preset.matches(weights)
                Button {
                    applyWeights(preset.weights)
                } label: {
                    Label(preset.title, systemImage: preset.systemImage)
                        .font(.caption.weight(isSelected ? .semibold : .medium))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .foregroundStyle(isSelected ? Color.accentColor : Color.primary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(
                            isSelected ? Color.accentColor.opacity(0.14) : TroveGlassTokens.recessedWellFill,
                            in: RoundedRectangle(cornerRadius: TroveGlassTokens.controlRadius, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: TroveGlassTokens.controlRadius, style: .continuous)
                                .strokeBorder(
                                    isSelected
                                        ? Color.accentColor.opacity(contrast == .increased ? 0.85 : 0.45)
                                        : (contrast == .increased ? Color.primary.opacity(0.28) : Color.clear),
                                    lineWidth: isSelected || contrast == .increased ? 1 : 0
                                )
                        )
                        .contentShape(RoundedRectangle(cornerRadius: TroveGlassTokens.controlRadius, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isSelected ? [.isSelected] : [])
                .help(preset.title)
            }
        }
    }

    // MARK: - Visual Proportion Bar

    private var proportionBar: some View {
        let norm = normalized
        return GeometryReader { geo in
            let totalW = max(1, geo.size.width)
            let gap: CGFloat = 2
            let activeSegments = [norm.semantic, norm.composition, norm.color].filter { $0 > 0.005 }.count
            let usableW = max(1, totalW - CGFloat(max(0, activeSegments - 1)) * gap)

            HStack(spacing: gap) {
                if norm.semantic > 0.005 {
                    Capsule(style: .continuous)
                        .fill(Color.accentColor)
                        .frame(width: max(4, usableW * CGFloat(norm.semantic)))
                }
                if norm.composition > 0.005 {
                    Capsule(style: .continuous)
                        .fill(Color.indigo)
                        .frame(width: max(4, usableW * CGFloat(norm.composition)))
                }
                if norm.color > 0.005 {
                    Capsule(style: .continuous)
                        .fill(Color.orange)
                        .frame(width: max(4, usableW * CGFloat(norm.color)))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(height: 6)
        .accessibilityHidden(true)
    }

    // MARK: - 3-Axis Weight Sliders

    private var slidersWell: some View {
        VStack(alignment: .leading, spacing: 8) {
            weightSliderRow(
                title: TroveL10n.t("visual_radar.axis.semantic", fallback: "画面语义"),
                engineTooltip: TroveL10n.t("visual_radar.axis.semantic_tip", fallback: "理解画面内容与主题（本地语义引擎）"),
                tint: Color.accentColor,
                percent: semanticPct,
                value: Binding(
                    get: { Double(weights.semantic) },
                    set: { weights.semantic = Float($0) }
                ),
                accessibilityLabel: TroveL10n.t("visual_radar.axis.semantic_a11y", fallback: "画面语义权重")
            )

            weightSliderRow(
                title: TroveL10n.t("visual_radar.axis.composition", fallback: "构图结构"),
                engineTooltip: TroveL10n.t("visual_radar.axis.composition_tip", fallback: "匹配画面布局与轮廓结构（FeaturePrint 视觉特征）"),
                tint: Color.indigo,
                percent: compositionPct,
                value: Binding(
                    get: { Double(weights.composition) },
                    set: { weights.composition = Float($0) }
                ),
                accessibilityLabel: TroveL10n.t("visual_radar.axis.composition_a11y", fallback: "构图结构权重")
            )

            weightSliderRow(
                title: TroveL10n.t("visual_radar.axis.color", fallback: "色彩氛围"),
                engineTooltip: TroveL10n.t("visual_radar.axis.color_tip", fallback: "匹配主色板与整体配色倾向（OKLab 感知色空间）"),
                tint: Color.orange,
                percent: colorPct,
                value: Binding(
                    get: { Double(weights.color) },
                    set: { weights.color = Float($0) }
                ),
                accessibilityLabel: TroveL10n.t("visual_radar.axis.color_a11y", fallback: "色彩氛围权重")
            )
        }
        .padding(8)
        .troveRecessedWell(cornerRadius: TroveGlassTokens.controlRadius)
    }

    private func weightSliderRow(
        title: String,
        engineTooltip: String,
        tint: Color,
        percent: Int,
        value: Binding<Double>,
        accessibilityLabel: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Circle()
                    .fill(tint)
                    .frame(width: 8, height: 8)
                    .accessibilityHidden(true)

                Text(title)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Spacer(minLength: 4)

                Text("\(percent)%")
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.primary)
                    .frame(minWidth: 36, alignment: .trailing)
            }
            .help(engineTooltip)

            Slider(value: value, in: 0.0...1.0, step: 0.05)
                .tint(tint)
                .disabled(!aiAllowed)
                .accessibilityLabel(accessibilityLabel)
                .accessibilityValue("\(percent)%")
        }
    }

    // MARK: - Readiness & Privacy Hints

    @ViewBuilder
    private var readinessHintIfNeeded: some View {
        if !aiAllowed {
            Text(TroveL10n.t(
                "visual_radar.privacy_blocked",
                fallback: "受文件夹隐私边界限制，已禁止对该素材执行多维视觉雷达检索。"
            ))
            .font(.caption2)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        } else if !isSemanticAvailable && !isCompositionAvailable {
            Text(TroveL10n.t(
                "visual_radar.fallback_oklab_hint",
                fallback: "当前将使用 OKLab 色彩通道检索；在智能中心建立语义或构图索引后可解锁全三轴融合。"
            ))
            .font(.caption2)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        } else if !isSemanticAvailable {
            Text(TroveL10n.t(
                "visual_radar.fallback_no_semantic_hint",
                fallback: "尚未建立语义索引，搜索将按构图和色彩的权重计算相似度。"
            ))
            .font(.caption2)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - Action Row

    private var actionRow: some View {
        HStack(spacing: 8) {
            TroveGlassPillButton(
                title: TroveL10n.t("visual_radar.search_btn", fallback: "按雷达权重检索"),
                systemImage: "scope",
                style: .accent,
                isDisabled: !aiAllowed,
                fillWidth: true,
                compact: false
            ) {
                onSearch(weights)
            }
            .help(aiAllowed
                ? TroveL10n.f(
                    "visual_radar.search_help",
                    fallback: "融合语义 %lld%% · 构图 %lld%% · 色彩 %lld%% 查找相似素材",
                    semanticPct,
                    compositionPct,
                    colorPct
                )
                : TroveL10n.t("visual_radar.privacy_blocked", fallback: "受文件夹隐私边界限制，已禁止对该素材执行多维视觉雷达检索。"))

            if !isPopover && !isBalancedDefault {
                TroveGlassPillButton(
                    title: TroveL10n.t("visual_radar.reset", fallback: "重置"),
                    style: .subtle,
                    isDisabled: !aiAllowed,
                    compact: false
                ) {
                    applyWeights(.balanced)
                }
                .help(TroveL10n.t("visual_radar.reset_help", fallback: "恢复默认均衡权重（50% · 30% · 20%）"))
            }
        }
    }

    private func applyWeights(_ next: VisualRadarWeights) {
        if reduceMotion || !appState.displayOptions.enableAnimations {
            weights = next
        } else {
            withAnimation(.easeInOut(duration: 0.16)) {
                weights = next
            }
        }
    }

    // MARK: - Positive / Negative Visual Recipe (`w₁·A + w₂·B - w₃·C`)

    private var recipeSection: some View {
        let multiSelCount = appState.selectedItemIndices.count

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Button {
                    appState.addItemToVisualRecipe(itemIdx: itemIdx, positive: true, defaultWeight: 1.0)
                } label: {
                    Label(TroveL10n.t("visual_recipe.add_pos", fallback: "+ 加入正向"), systemImage: "plus.circle.fill")
                        .font(.caption.weight(.medium))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(!aiAllowed)
                .help(TroveL10n.t("visual_recipe.add_pos_help", fallback: "将当前素材加入正向参考（+A，增强相似特征）"))

                Button {
                    appState.addItemToVisualRecipe(itemIdx: itemIdx, positive: false, defaultWeight: 0.8)
                } label: {
                    Label(TroveL10n.t("visual_recipe.add_neg", fallback: "- 加入负向"), systemImage: "minus.circle.fill")
                        .font(.caption.weight(.medium))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(!aiAllowed)
                .help(TroveL10n.t("visual_recipe.add_neg_help", fallback: "将当前素材加入负向参考（-C，排除该类特征）"))
                VisualRecipePresets(app: appState, recipe: recipeStore)
            }

            if multiSelCount > 1 {
                Button {
                    appState.addSelectedItemsToVisualRecipe(positive: true)
                } label: {
                    Label(
                        TroveL10n.f("visual_recipe.add_multi", fallback: "批量加入已选 %d 项为正向参考", min(8, multiSelCount)),
                        systemImage: "square.stack.3d.up"
                    )
                    .font(.caption2.weight(.medium))
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }

            if !recipeStore.formulaSummary.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "function")
                        .font(.caption2)
                        .foregroundStyle(Color.accentColor)
                    Text(recipeStore.formulaSummary)
                        .font(.caption2.monospacedDigit().weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                    Spacer(minLength: 4)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(Color.accentColor.opacity(0.09), in: RoundedRectangle(cornerRadius: TroveGlassTokens.controlRadius, style: .continuous))
            }

            VStack(alignment: .leading, spacing: 8) {
                if recipeStore.entries.isEmpty {
                    Text(TroveL10n.t(
                        "visual_recipe.empty_hint",
                        fallback: "组合多张参考图（如 +A +B -C）调节正负权重，还可叠加文本语义词一键反查全库。"
                    ))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                } else {
                    let letters = ["A", "B", "C", "D", "E", "F", "G", "H"]
                    ForEach(Array(recipeStore.entries.enumerated()), id: \.element.id) { idx, entry in
                        recipeEntryRow(
                            entry: entry,
                            symbol: idx < letters.count ? letters[idx] : "#\(idx + 1)"
                        )
                    }
                }
            }
            .padding(8)
            .troveRecessedWell(cornerRadius: TroveGlassTokens.controlRadius)

            VStack(alignment: .leading, spacing: 6) {
                TextField(
                    TroveL10n.t("visual_recipe.text_ph", fallback: "可选叠加语义词（如：暖阳、极简留白）"),
                    text: $recipeStore.textOverlay
                )
                .textFieldStyle(.roundedBorder)
                .font(.caption)
                .accessibilityLabel(TroveL10n.t("visual_recipe.text_a11y", fallback: "视觉配方叠加文本词"))

                if !recipeStore.textOverlay.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    HStack(spacing: 6) {
                        Text(TroveL10n.t("visual_recipe.text_weight", fallback: "文本权重"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Slider(
                            value: Binding(
                                get: { Double(recipeStore.textWeight) },
                                set: { recipeStore.textWeight = Float($0) }
                            ),
                            in: 0.0...1.0,
                            step: 0.05
                        )
                        .accessibilityLabel(TroveL10n.t("visual_recipe.text_weight", fallback: "文本权重"))
                        Text(String(format: "+%.2f", recipeStore.textWeight))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(width: 36, alignment: .trailing)
                    }
                }

                Toggle(
                    TroveL10n.t("visual_recipe.v100.orthogonal", fallback: "纯净概念排除"),
                    isOn: $orthogonalErasureEnabled
                )
                .toggleStyle(.checkbox)
                .font(.caption2)
                .help(TroveL10n.t(
                    "visual_recipe.v100.orthogonal_help",
                    fallback: "以正交投影精确去除负向参考特征（Gram-Schmidt），避免直接相减造成画面主题偏移"
                ))

                Toggle(
                    TroveL10n.t("visual_recipe.exclude_self", fallback: "结果中排除参考图自身"),
                    isOn: $recipeStore.excludeInputItems
                )
                .toggleStyle(.checkbox)
                .font(.caption2)
            }

            if !isSemanticAvailable {
                Text(TroveL10n.t(
                    "visual_recipe.need_semantic_hint",
                    fallback: "视觉配方需要本地语义索引，请先在智能中心建立语义索引。"
                ))
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 8) {
                TroveGlassPillButton(
                    title: recipeStore.isSearching
                        ? TroveL10n.t("visual_recipe.searching_btn", fallback: "配方检索中…")
                        : TroveL10n.t("visual_recipe.search_btn", fallback: "按视觉配方反查全库"),
                    systemImage: "sparkles",
                    style: .accent,
                    isDisabled: !isSemanticAvailable || !recipeStore.hasActiveTerms || recipeStore.isSearching,
                    fillWidth: true,
                    compact: false
                ) {
                    runRecipeSearchWithOrthogonalOption()
                }
                .help(TroveL10n.t("visual_recipe.search_help", fallback: "执行正负向向量线性组合并检索全库最匹配素材"))

                if !isPopover && recipeStore.hasActiveTerms {
                    TroveGlassPillButton(
                        title: TroveL10n.t("visual_recipe.clear_btn", fallback: "清空"),
                        style: .subtle,
                        isDisabled: recipeStore.isSearching,
                        compact: false
                    ) {
                        recipeStore.clear()
                    }
                    .help(TroveL10n.t("visual_recipe.clear_help", fallback: "清空视觉配方中的所有参考素材与叠加词"))
                }
            }
        }
    }

    // MARK: - Orthogonal Concept Erasure Execution

    private func runRecipeSearchWithOrthogonalOption() {
        let hasNegative = recipeStore.entries.contains { !$0.isPositive && abs($0.weight) > 0.01 }
        let hasPositive = recipeStore.entries.contains { $0.isPositive && abs($0.weight) > 0.01 }

        // When Orthogonal Concept Erasure is enabled with positive + negative reference images,
        // solve the tiny k×k Gram system G·β = Nᵀ·q₊ over #77 binary vectors so the resulting
        // weighted combination passed to Rust `recipeSearch` is strictly orthogonal to span(C⁻)
        // (eliminating negative-weight overshoot/drift while running natively at 500k scale).
        if orthogonalErasureEnabled, hasPositive, hasNegative, let lib = appState.libHandle {
            let snap = semanticEngine.vectorReadSnapshot()
            if !snap.isEmpty {
                let entries = recipeStore.entries.filter { abs($0.weight) > 0.01 }
                let excludeInputs = recipeStore.excludeInputItems
                let cleanText = recipeStore.textOverlay.trimmingCharacters(in: .whitespacesAndNewlines)
                let textWeight = recipeStore.textWeight
                let sens = appState.semanticSensitivity
                let packId = aiModels.activeSemanticPackId
                let formulaSummary = recipeStore.formulaSummary

                var safeEntries: [VisualRecipeEntry] = []
                for e in entries {
                    guard let idx = appState.itemIndex(forItemId: e.itemId),
                          let brief = lib.itemBrief(itemIdx: idx), brief.id == e.itemId, brief.isDeleted != true,
                          AppState.isAIIndexingAllowed(brief: brief, restrictedAIFolderIds: appState.restrictedAIFolderIds())
                    else { continue }
                    safeEntries.append(e)
                }
                guard !safeEntries.isEmpty else {
                    appState.showToast(
                        TroveL10n.t("visual_recipe.toast.privacy_blocked", fallback: "该素材受隐私规则保护，未加入视觉配方"),
                        severity: .warning
                    )
                    return
                }

                appState.semanticSearchTask?.cancel()
                appState.isSemanticSearching = false
                recipeStore.isSearching = true
                appState.semanticSearchTask = Task { @MainActor in
                    let t0 = CFAbsoluteTimeGetCurrent()
                    let orthoTerms: [(itemId: String, weight: Float)] = await Task.detached(priority: .userInitiated) {
                        let ids = safeEntries.map(\.itemId)
                        let mat = snap.vectorMatrix(for: ids)
                        guard mat.dim > 0, !mat.ids.isEmpty else {
                            return safeEntries.map { ($0.itemId, $0.weight) }
                        }
                        let d = mat.dim
                        var vecById: [String: [Float]] = [:]
                        vecById.reserveCapacity(mat.ids.count)
                        for (row, iid) in mat.ids.enumerated() {
                            let s = row * d
                            if let unit = WarburgVectorMath.l2Normalize(Array(mat.matrix[s..<(s + d)])) {
                                vecById[iid] = unit
                            }
                        }

                        var posVec = [Float](repeating: 0, count: d)
                        var posTerms: [(itemId: String, weight: Float)] = []
                        var negEntries: [(entry: VisualRecipeEntry, vec: [Float])] = []

                        for e in safeEntries {
                            if e.isPositive {
                                posTerms.append((e.itemId, e.magnitude))
                                if let v = vecById[e.itemId] {
                                    for i in 0..<d { posVec[i] += v[i] * e.magnitude }
                                }
                            } else if let v = vecById[e.itemId] {
                                negEntries.append((e, v))
                            }
                        }

                        var posNormSq: Float = 0
                        for x in posVec { posNormSq += x * x }
                        let posNorm = sqrt(posNormSq)
                        guard posNorm > 1e-6, !negEntries.isEmpty else {
                            return safeEntries.map { ($0.itemId, $0.weight) }
                        }

                        // Solve regularized Gram system (NᵀN + εI) β = Nᵀ·posVec so posVec - Σ βⱼ nⱼ ⊥ span(N)
                        let k = negEntries.count
                        var gram = [[Double]](repeating: [Double](repeating: 0.0, count: k), count: k)
                        var rhs = [Double](repeating: 0.0, count: k)
                        for a in 0..<k {
                            rhs[a] = Double(WarburgVectorMath.dot(posVec, negEntries[a].vec))
                            for b in 0..<k {
                                var g = Double(WarburgVectorMath.dot(negEntries[a].vec, negEntries[b].vec))
                                if a == b { g += 1e-4 }
                                gram[a][b] = g
                            }
                        }
                        let beta = WarburgVectorMath.solveLinearSystem(gram, rhs)

                        var outTerms = posTerms
                        for j in 0..<k {
                            let e = negEntries[j].entry
                            let strength = Double(min(1.25, max(0.2, e.magnitude)))
                            let rawCoeff = beta[j] * strength
                            // Only erase positive projection components (avoid flipping orthogonal/negatively correlated concepts)
                            let clampedCoeff = Float(max(0.05 * Double(posNorm), min(Double(posNorm) * 1.5, max(0.0, rawCoeff))))
                            outTerms.append((e.itemId, -clampedCoeff))
                        }
                        return outTerms
                    }.value

                    guard !Task.isCancelled, appState.libHandle === lib else { return }
                    do {
                        let output = try await semanticEngine.recipeSearch(
                            terms: orthoTerms,
                            textQuery: cleanText,
                            textWeight: textWeight,
                            excludeTermIds: excludeInputs,
                            allowedIds: nil,
                            lexicalRankedIds: nil,
                            sensitivity: sens,
                            packId: packId
                        )
                        guard !Task.isCancelled, appState.libHandle === lib else { return }
                        recipeStore.isSearching = false

                        var safeIds: [String] = []
                        var scores: [String: Float] = [:]
                        for h in output.hits {
                            if appState.isItemHiddenInLockedVault(itemId: h.id) { continue }
                            if let idx = appState.itemIndex(forItemId: h.id), !appState.isAIIndexingAllowed(itemIdx: idx) {
                                continue
                            }
                            safeIds.append(h.id)
                            scores[h.id] = h.probability
                        }
                        recipeStore.lastResultCount = safeIds.count
                        recipeStore.lastMissingCount = output.missingItemIds.count
                        appState.semanticLatencyMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0

                        if safeIds.isEmpty {
                            appState.showToast(TroveL10n.t("visual_recipe.toast.no_hits", fallback: "未找到符合当前视觉配方的匹配素材"))
                            return
                        }
                        if appState.scope == .people || appState.scope == .moodboards {
                            appState.setScope(.all)
                        }
                        appState.searchDSL.matchSources = SearchMatchSources(visual: "recipe")
                        appState.semanticScoreById = scores
                        appState.activeWhitelistIds = safeIds
                        appState.activeSimilarityBanner = TroveL10n.f(
                            "visual_recipe.v100.ortho_banner",
                            fallback: "正交配方 ⊥「%@」（%lld 项）",
                            formulaSummary,
                            safeIds.count
                        )
                        appState.runQueryAndLayout()
                    } catch {
                        guard !Task.isCancelled, appState.libHandle === lib else { return }
                        recipeStore.isSearching = false
                        appState.runVisualRecipeSearch()
                    }
                }
                return
            }
        }

        appState.runVisualRecipeSearch()
    }

    // MARK: - Warburg "Good Neighbors / Antipode" Resonance Strip

    @ViewBuilder
    private var warburgResonanceSection: some View {
        if aiAllowed && (isSemanticAvailable || appState.totalItems >= 4) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: warburgPole == .goodNeighbors ? "point.3.connected.trianglepath.dotted" : "arrow.left.arrow.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(warburgPole == .goodNeighbors ? Color.accentColor : Color.purple)

                    Text(TroveL10n.t("visual_radar.v100.warburg.title", fallback: "视觉联想"))
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .help(TroveL10n.t("visual_radar.v100.warburg.help", fallback: "自动探索视觉语义相近的延伸灵感，或情绪与构图形成鲜明对照的素材"))

                    Spacer(minLength: 4)

                    Picker(TroveL10n.t("visual_radar.v100.warburg.pole_picker", fallback: "联想方向"), selection: $warburgPole) {
                        Text(TroveL10n.t("visual_radar.v100.warburg.neighbors", fallback: "延伸灵感")).tag(WarburgResonancePole.goodNeighbors)
                        Text(TroveL10n.t("visual_radar.v100.warburg.antipode", fallback: "视觉反差")).tag(WarburgResonancePole.antipode)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(width: 112)
                    .controlSize(.mini)
                }

                if warburgStore.isLoading {
                    HStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.mini)
                        Text(TroveL10n.t("visual_radar.v100.warburg.loading", fallback: "正在计算多样化共振…"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .frame(height: 54)
                } else if warburgStore.items.isEmpty {
                    Text(
                        isSemanticAvailable
                            ? TroveL10n.t("visual_radar.v100.warburg.empty", fallback: "当前素材暂无足够语义向量形成共振对照")
                            : TroveL10n.t("visual_radar.v100.warburg.need_vec", fallback: "建立语义索引后可解锁好邻居与反题共振带")
                    )
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 6)
                } else {
                    HStack(spacing: 6) {
                        ForEach(warburgStore.items) { hit in
                            VStack(spacing: 4) {
                                Button {
                                    appState.setSelection([hit.itemIdx], primary: hit.itemIdx)
                                    appState.openLightbox(itemIdx: hit.itemIdx)
                                } label: {
                                    ZStack(alignment: .bottomTrailing) {
                                        WarburgResonanceThumbView(thumbPath: hit.thumbPath)
                                            .frame(width: 44, height: 44)
                                            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                                            .overlay(
                                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                                    .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.6)
                                            )

                                        Text(String(format: "%.0f%%", hit.resonanceScore * 100))
                                            .font(.caption2.monospacedDigit().weight(.semibold))
                                            .foregroundStyle(.primary)
                                            .padding(.horizontal, 4)
                                            .padding(.vertical, 2)
                                            .background(.ultraThinMaterial, in: Capsule())
                                            .padding(2)
                                    }
                                }
                                .buttonStyle(.plain)
                                .help(TroveL10n.f("visual_radar.v100.warburg.open_help", fallback: "点按跳转查看「%@」", hit.name))
                                .accessibilityLabel(TroveL10n.f("visual_radar.v100.warburg.open_help", fallback: "点按跳转查看「%@」", hit.name))
                                .contextMenu {
                                    Button {
                                        appState.addItemToVisualRecipe(itemIdx: hit.itemIdx, positive: true, defaultWeight: 0.8)
                                        panelMode = .recipe
                                    } label: {
                                        Label(TroveL10n.t("visual_recipe.add_pos", fallback: "+ 加入正向"), systemImage: "plus.circle")
                                    }
                                    Button {
                                        appState.addItemToVisualRecipe(itemIdx: hit.itemIdx, positive: false, defaultWeight: 0.7)
                                        panelMode = .recipe
                                    } label: {
                                        Label(TroveL10n.t("visual_recipe.add_neg", fallback: "- 加入负向"), systemImage: "minus.circle")
                                    }
                                }
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(8)
            .troveRecessedWell(cornerRadius: TroveGlassTokens.controlRadius)
        }
    }

    private func recipeEntryRow(entry: VisualRecipeEntry, symbol: String) -> some View {
        let signTint: Color = entry.isPositive ? Color.accentColor : Color.orange
        let formattedWeight = String(format: "%@%.1f", entry.isPositive ? "+" : "-", entry.magnitude)

        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                VisualRecipeThumbView(thumbPath: entry.thumbPath)

                Button {
                    recipeStore.setSign(itemId: entry.itemId, positive: !entry.isPositive)
                } label: {
                    Text("\(entry.isPositive ? "+" : "-")\(symbol)")
                        .font(.caption2.monospacedDigit().weight(.semibold))
                        .foregroundStyle(signTint)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(signTint.opacity(0.14), in: Capsule())
                }
                .buttonStyle(.plain)
                .help(TroveL10n.t("visual_recipe.toggle_sign_help", fallback: "切换正向 (+) / 负向 (-) 参考极性"))
                .accessibilityLabel(TroveL10n.f("visual_recipe.toggle_sign_a11y", fallback: "切换 %@ 的正向或负向极性", entry.displayName))

                Text(entry.displayName)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Spacer(minLength: 4)

                Text(formattedWeight)
                    .font(.caption2.monospacedDigit().weight(.semibold))
                    .foregroundStyle(signTint)
                    .frame(minWidth: 30, alignment: .trailing)

                Button {
                    recipeStore.removeEntry(itemId: entry.itemId)
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .help(TroveL10n.t("visual_recipe.remove_term_help", fallback: "从视觉配方移除该参考图"))
                .accessibilityLabel(TroveL10n.f("visual_recipe.remove_term_a11y", fallback: "移除参考图 %@", entry.displayName))
            }

            Slider(
                value: Binding(
                    get: { Double(entry.magnitude) },
                    set: { recipeStore.setMagnitude(itemId: entry.itemId, magnitude: Float($0)) }
                ),
                in: 0.1...1.5,
                step: 0.1
            )
            .tint(signTint)
            .accessibilityLabel(TroveL10n.f("visual_recipe.weight_a11y", fallback: "%@ 权重", entry.displayName))
            .accessibilityValue(formattedWeight)
        }
    }
}

/// Async micro-thumbnail loader for visual recipe entries (avoids disk decode on MainActor slider drags).
private struct VisualRecipeThumbView: View {
    let thumbPath: String?
    @ViewState private var image: NSImage? = nil

    var body: some View {
        Group {
            if let img = image {
                Image(nsImage: img)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                Image(systemName: "photo")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
            }
        }
        .frame(width: 22, height: 22)
        .background(Color.primary.opacity(0.06))
        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
        .task(id: thumbPath ?? "") {
            guard let path = thumbPath, !path.isEmpty else {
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

/// Collapsible Inspector section hosting `VisualRadarControlView` directly inside `InspectorView`.
struct InspectorVisualRadarSection: View {
    @ObservedObject var appState: AppState
    let itemIdx: UInt32
    let aiAllowed: Bool
    let onRunRadar: (VisualRadarWeights) -> Void

    var body: some View {
        InspectorDisclosureSection(
            TroveL10n.t("visual_radar.title", fallback: "多维视觉雷达"),
            initiallyExpanded: false,
            animationsEnabled: appState.displayOptions.enableAnimations,
            storageKey: "inspector.visualRadar"
        ) {
            VisualRadarControlView(
                appState: appState,
                semanticEngine: appState.semanticEngine,
                vision: appState.vision,
                aiModels: appState.aiModels,
                itemIdx: itemIdx,
                aiAllowed: aiAllowed,
                isPopover: false,
                onSearch: onRunRadar
            )
        }
    }
}

// MARK: - Interactive Barycentric Triangle Pad (Semantic × Composition × Color)

private struct VisualRadarBarycentricPad: View {
    @Binding var weights: VisualRadarWeights
    let isEnabled: Bool
    let semanticPct: Int
    let compositionPct: Int
    let colorPct: Int
    let onDragChanged: (VisualRadarWeights) -> Void
    let onDragEnded: (VisualRadarWeights) -> Void

    @ViewState private var isDragging: Bool = false

    private struct TriangleVertices {
        let top: CGPoint    // Semantic (SigLIP 2)
        let left: CGPoint   // Composition (FeaturePrint)
        let right: CGPoint  // Color (OKLab)
    }

    private func vertices(in size: CGSize) -> TriangleVertices {
        let padTop: CGFloat = 20
        let padBottom: CGFloat = 24
        let availH = max(48, size.height - padTop - padBottom)
        let maxHalfW = max(40, (size.width - 44) * 0.5)
        let sideFromH = availH / (sqrt(3.0) * 0.5)
        let halfW = min(maxHalfW, sideFromH * 0.5)
        let triH = halfW * sqrt(3.0)
        let cx = size.width * 0.5
        let topY = padTop + max(0, (availH - triH) * 0.5)
        let baseY = topY + triH
        return TriangleVertices(
            top: CGPoint(x: cx, y: topY),
            left: CGPoint(x: cx - halfW, y: baseY),
            right: CGPoint(x: cx + halfW, y: baseY)
        )
    }

    private func puckPoint(in size: CGSize) -> CGPoint {
        let v = vertices(in: size)
        let n = weights.normalized
        let s = CGFloat(n.semantic)
        let c = CGFloat(n.composition)
        let p = CGFloat(n.color)
        return CGPoint(
            x: s * v.top.x + c * v.left.x + p * v.right.x,
            y: s * v.top.y + c * v.left.y + p * v.right.y
        )
    }

    private func weightsFromPoint(_ pt: CGPoint, in size: CGSize) -> VisualRadarWeights {
        let v = vertices(in: size)
        let det = (v.left.y - v.right.y) * (v.top.x - v.right.x)
            + (v.right.x - v.left.x) * (v.top.y - v.right.y)
        guard abs(det) > 1e-4 else { return .balanced }

        let uRaw = ((v.left.y - v.right.y) * (pt.x - v.right.x)
            + (v.right.x - v.left.x) * (pt.y - v.right.y)) / det
        let vRaw = ((v.right.y - v.top.y) * (pt.x - v.right.x)
            + (v.top.x - v.right.x) * (pt.y - v.right.y)) / det
        let wRaw = 1.0 - uRaw - vRaw

        // Project onto the standard 2-simplex Δ² so edge/corner drags snap cleanly to pure axes.
        let projected = projectOntoSimplex(Double(uRaw), Double(vRaw), Double(wRaw))
        let quant: (Double) -> Float = { Float((($0 * 100.0).rounded()) / 100.0) }
        return VisualRadarWeights(
            semantic: quant(projected.0),
            composition: quant(projected.1),
            color: quant(projected.2)
        )
    }

    private func projectOntoSimplex(_ a: Double, _ b: Double, _ c: Double) -> (Double, Double, Double) {
        if a >= 0 && b >= 0 && c >= 0 {
            let sum = a + b + c
            return sum > 1e-6 ? (a / sum, b / sum, c / sum) : (1.0 / 3.0, 1.0 / 3.0, 1.0 / 3.0)
        }
        // Duchi et al. (2008) exact Euclidean projection onto Δ²
        let vals = [a, b, c]
        let sorted = vals.sorted(by: >)
        var cssv = 0.0
        var rho = 0
        for i in 0..<3 {
            cssv += sorted[i]
            let t = (cssv - 1.0) / Double(i + 1)
            if sorted[i] - t > 0 {
                rho = i
            }
        }
        let theta = (sorted[0...rho].reduce(0, +) - 1.0) / Double(rho + 1)
        let x0 = max(0.0, a - theta)
        let x1 = max(0.0, b - theta)
        let x2 = max(0.0, c - theta)
        let total = x0 + x1 + x2
        guard total > 1e-6 else { return (1.0 / 3.0, 1.0 / 3.0, 1.0 / 3.0) }
        return (x0 / total, x1 / total, x2 / total)
    }

    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            let v = vertices(in: size)
            let puck = puckPoint(in: size)

            ZStack {
                Canvas { ctx, canvasSize in
                    let cv = vertices(in: canvasSize)
                    var tri = Path()
                    tri.move(to: cv.top)
                    tri.addLine(to: cv.left)
                    tri.addLine(to: cv.right)
                    tri.closeSubpath()

                    // Soft radial gradient fill representing the 3 visual modalities
                    ctx.fill(
                        tri,
                        with: .linearGradient(
                            Gradient(colors: [
                                Color.accentColor.opacity(0.16),
                                Color.indigo.opacity(0.11),
                                Color.orange.opacity(0.13),
                            ]),
                            startPoint: cv.top,
                            endPoint: CGPoint(x: (cv.left.x + cv.right.x) * 0.5, y: cv.left.y)
                        )
                    )

                    // Barycentric contour rings (33% & 66%)
                    for frac in [CGFloat(1.0 / 3.0), CGFloat(2.0 / 3.0)] {
                        let cx = (cv.top.x + cv.left.x + cv.right.x) / 3.0
                        let cy = (cv.top.y + cv.left.y + cv.right.y) / 3.0
                        var ring = Path()
                        ring.move(to: CGPoint(x: cx + (cv.top.x - cx) * frac, y: cy + (cv.top.y - cy) * frac))
                        ring.addLine(to: CGPoint(x: cx + (cv.left.x - cx) * frac, y: cy + (cv.left.y - cy) * frac))
                        ring.addLine(to: CGPoint(x: cx + (cv.right.x - cx) * frac, y: cy + (cv.right.y - cy) * frac))
                        ring.closeSubpath()
                        ctx.stroke(ring, with: .color(Color.primary.opacity(0.08)), lineWidth: 0.7)
                    }

                    // Guiding lines from puck to each vertex weighted by axis proportion
                    let n = weights.normalized
                    let curPuck = puckPoint(in: canvasSize)
                    let spokes: [(CGPoint, Color, Double)] = [
                        (cv.top, Color.accentColor, Double(n.semantic)),
                        (cv.left, Color.indigo, Double(n.composition)),
                        (cv.right, Color.orange, Double(n.color)),
                    ]
                    for (vertex, col, w) in spokes {
                        var spoke = Path()
                        spoke.move(to: curPuck)
                        spoke.addLine(to: vertex)
                        ctx.stroke(
                            spoke,
                            with: .color(col.opacity(0.18 + 0.55 * w)),
                            style: StrokeStyle(lineWidth: 0.9 + CGFloat(w) * 1.4, lineCap: .round)
                        )
                    }

                    // Triangle border
                    ctx.stroke(tri, with: .color(Color.primary.opacity(0.22)), lineWidth: 1.0)

                    // Vertex anchor dots
                    for (vertex, col, _) in spokes {
                        let dotRect = CGRect(x: vertex.x - 3.5, y: vertex.y - 3.5, width: 7, height: 7)
                        ctx.fill(Path(ellipseIn: dotRect), with: .color(col))
                    }
                }

                // Vertex Labels with live percentages
                Text(TroveL10n.f("visual_radar.v100.vertex.sem", fallback: "语义 %lld%%", semanticPct))
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
                    .position(x: v.top.x, y: max(10, v.top.y - 12))

                Text(TroveL10n.f("visual_radar.v100.vertex.comp", fallback: "构图 %lld%%", compositionPct))
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(Color.indigo)
                    .position(x: max(36, v.left.x - 4), y: min(size.height - 10, v.left.y + 12))

                Text(TroveL10n.f("visual_radar.v100.vertex.col", fallback: "色彩 %lld%%", colorPct))
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(Color.orange)
                    .position(x: min(size.width - 36, v.right.x + 4), y: min(size.height - 10, v.right.y + 12))

                // Interactive Draggable Barycentric Puck
                Circle()
                    .fill(Color.accentColor)
                    .frame(width: isDragging ? 15 : 13, height: isDragging ? 15 : 13)
                    .overlay(Circle().strokeBorder(Color(nsColor: .windowBackgroundColor), lineWidth: 2))
                    .shadow(color: TroveGlassTokens.panelShadow, radius: isDragging ? 4 : 2.5, y: 1)
                    .position(puck)
                    .opacity(isEnabled ? 1.0 : 0.45)
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard isEnabled else { return }
                        isDragging = true
                        let next = weightsFromPoint(value.location, in: size)
                        weights = next
                        onDragChanged(next)
                    }
                    .onEnded { value in
                        guard isEnabled else { return }
                        isDragging = false
                        let finalW = weightsFromPoint(value.location, in: size)
                        weights = finalW
                        onDragEnded(finalW)
                    }
            )
        }
        .padding(4)
        .troveRecessedWell(cornerRadius: TroveGlassTokens.controlRadius)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(TroveL10n.t("visual_radar.v100.pad_a11y", fallback: "重心三角多维视觉权重画板"))
        .accessibilityValue(
            TroveL10n.f(
                "visual_radar.v100.pad_value",
                fallback: "语义 %lld%%，构图 %lld%%，色彩 %lld%%",
                semanticPct,
                compositionPct,
                colorPct
            )
        )
    }
}

// MARK: - Warburg "Good Neighbors / Antipode" Resonance Engine (Standalone Store)

enum WarburgResonancePole: String, CaseIterable, Identifiable, Sendable {
    case goodNeighbors
    case antipode

    var id: String { rawValue }
}

struct WarburgResonanceHit: Identifiable, Equatable, Sendable {
    var id: String { itemId }
    let itemId: String
    let itemIdx: UInt32
    let name: String
    let thumbPath: String?
    let resonanceScore: Float
}

private enum WarburgVectorMath {
    nonisolated static func dot(_ a: [Float], _ b: [Float]) -> Float {
        let n = min(a.count, b.count)
        var s: Float = 0
        for i in 0..<n { s += a[i] * b[i] }
        return s
    }

    nonisolated static func l2Normalize(_ v: [Float]) -> [Float]? {
        var normSq: Float = 0
        for x in v { normSq += x * x }
        guard normSq > 1e-8 else { return nil }
        let inv = 1.0 / sqrt(normSq)
        return v.map { $0 * inv }
    }

    /// Gaussian elimination with partial pivoting for tiny k×k Gram matrices (k <= 8).
    nonisolated static func solveLinearSystem(_ aIn: [[Double]], _ bIn: [Double]) -> [Double] {
        let n = bIn.count
        guard n > 0 else { return [] }
        var a = aIn
        var b = bIn
        for col in 0..<n {
            var pivot = col
            var maxVal = abs(a[col][col])
            for row in (col + 1)..<n {
                let v = abs(a[row][col])
                if v > maxVal {
                    maxVal = v
                    pivot = row
                }
            }
            if maxVal < 1e-10 { continue }
            if pivot != col {
                a.swapAt(col, pivot)
                b.swapAt(col, pivot)
            }
            let diag = a[col][col]
            for row in (col + 1)..<n {
                let f = a[row][col] / diag
                for c in col..<n { a[row][c] -= f * a[col][c] }
                b[row] -= f * b[col]
            }
        }
        var x = [Double](repeating: 0.0, count: n)
        for row in stride(from: n - 1, through: 0, by: -1) {
            var sum = b[row]
            for c in (row + 1)..<n { sum -= a[row][c] * x[c] }
            let diag = a[row][row]
            x[row] = abs(diag) > 1e-10 ? (sum / diag) : 0.0
        }
        return x
    }
}

@MainActor
final class WarburgResonanceStore: ObservableObject {
    static let shared = WarburgResonanceStore()

    @Published private(set) var items: [WarburgResonanceHit] = []
    @Published private(set) var isLoading: Bool = false

    private var fetchTask: Task<Void, Never>?
    private var lastKey: String = ""

    init() {}

    func reset() {
        fetchTask?.cancel()
        fetchTask = nil
        lastKey = ""
        if !items.isEmpty { items = [] }
        if isLoading { isLoading = false }
    }

    func refresh(itemIdx: UInt32, pole: WarburgResonancePole, appState: AppState) {
        guard let lib = appState.libHandle,
              !appState.isItemHiddenInLockedVault(itemIdx: itemIdx),
              appState.isAIIndexingAllowed(itemIdx: itemIdx),
              let brief = lib.itemBrief(itemIdx: itemIdx),
              !brief.id.isEmpty
        else {
            items = []
            isLoading = false
            return
        }

        let key = "\(appState.libraryPath)|\(brief.id)|\(pole.rawValue)|\(appState.semanticEngine.indexedCount)"
        if key == lastKey && !items.isEmpty { return }
        lastKey = key

        let engine = appState.semanticEngine
        let snap = engine.vectorReadSnapshot()
        guard !snap.isEmpty else {
            items = []
            isLoading = false
            return
        }

        let anchorId = brief.id
        let packId = appState.aiModels.activeSemanticPackId
        let termWeight: Float = (pole == .goodNeighbors) ? 1.0 : -1.0
        isLoading = true
        fetchTask?.cancel()

        fetchTask = Task { @MainActor [weak self, weak appState] in
            guard let self, let appState else { return }

            let candidates: [(id: String, score: Float)] = await {
                guard let output = try? await engine.recipeSearch(
                    terms: [(itemId: anchorId, weight: termWeight)],
                    textQuery: "",
                    textWeight: 0.0,
                    excludeTermIds: true,
                    allowedIds: nil,
                    lexicalRankedIds: nil,
                    sensitivity: .broad,
                    packId: packId
                ) else { return [] }

                let rawPool = Array(output.hits.prefix(48))
                guard !rawPool.isEmpty else { return [] }

                // DPP-inspired greedy MMR diversification (`beta = 0.65`) over #77 binary vectors
                return await Task.detached(priority: .utility) {
                    let candIds = rawPool.map(\.id)
                    let mat = snap.vectorMatrix(for: candIds)
                    var vecById: [String: [Float]] = [:]
                    if mat.dim > 0 {
                        vecById.reserveCapacity(mat.ids.count)
                        for (row, iid) in mat.ids.enumerated() {
                            let s = row * mat.dim
                            if let unit = WarburgVectorMath.l2Normalize(Array(mat.matrix[s..<(s + mat.dim)])) {
                                vecById[iid] = unit
                            }
                        }
                    }

                    struct PoolItem {
                        let id: String
                        let rel: Float
                        let vec: [Float]?
                    }
                    var remaining: [PoolItem] = rawPool.map { h in
                        PoolItem(
                            id: h.id,
                            rel: max(0.05, min(0.99, h.probability)),
                            vec: vecById[h.id]
                        )
                    }

                    let beta: Float = 0.65
                    var chosen: [PoolItem] = []
                    while chosen.count < 5 && !remaining.isEmpty {
                        var bestIdx = 0
                        var bestObj: Float = -Float.greatestFiniteMagnitude
                        for (i, cand) in remaining.enumerated() {
                            var maxSim: Float = 0
                            if let cv = cand.vec {
                                for prev in chosen {
                                    if let pv = prev.vec {
                                        let s = max(0, WarburgVectorMath.dot(cv, pv))
                                        if s > maxSim { maxSim = s }
                                    }
                                }
                            }
                            let obj = beta * cand.rel - (1.0 - beta) * maxSim
                            if obj > bestObj {
                                bestObj = obj
                                bestIdx = i
                            }
                        }
                        chosen.append(remaining.remove(at: bestIdx))
                    }
                    return chosen.map { ($0.id, $0.rel) }
                }.value
            }()

            guard !Task.isCancelled, appState.libHandle === lib else { return }
            var resolved: [WarburgResonanceHit] = []
            resolved.reserveCapacity(candidates.count)
            for c in candidates {
                if appState.isItemHiddenInLockedVault(itemId: c.id) { continue }
                guard let idx = appState.itemIndex(forItemId: c.id),
                      appState.isAIIndexingAllowed(itemIdx: idx),
                      let b = lib.itemBrief(itemIdx: idx),
                      b.isDeleted != true
                else { continue }
                resolved.append(WarburgResonanceHit(
                    itemId: c.id,
                    itemIdx: idx,
                    name: b.name,
                    thumbPath: lib.thumbPath(itemIdx: idx) ?? lib.originalPath(itemIdx: idx),
                    resonanceScore: c.score
                ))
                if resolved.count >= 5 { break }
            }
            self.items = resolved
            self.isLoading = false
        }
    }
}

private extension Array {
    var nonEmptyOrNil: [Element]? { isEmpty ? nil : self }
}

private struct WarburgResonanceThumbView: View {
    let thumbPath: String?
    @ViewState private var image: NSImage? = nil

    var body: some View {
        Group {
            if let img = image {
                Image(nsImage: img)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                Rectangle()
                    .fill(Color.primary.opacity(0.06))
                    .overlay(
                        Image(systemName: "photo")
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                    )
            }
        }
        .task(id: thumbPath ?? "") {
            guard let path = thumbPath, !path.isEmpty else {
                image = nil
                return
            }
            let decoded: NSImage? = await Task.detached(priority: .utility) {
                guard let cg = AICoreMLSupport.loadCGImage(path: path, maxSide: 96) else { return nil }
                return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
            }.value
            if !Task.isCancelled {
                image = decoded
            }
        }
    }
}

// MARK: - Contract C (W8): Canvas Floating Visual Recipe Dock (`w₁·A + w₂·B - w₃·C`)

struct VisualRecipeFloatingDockView: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var recipeStore: VisualRecipeSessionStore

    init(appState: AppState) {
        self.appState = appState
        self._recipeStore = ObservedObject(wrappedValue: appState.visualRecipe)
    }

    var body: some View {
        if recipeStore.hasActiveTerms {
            HStack(spacing: 8) {
                HStack(spacing: 5) {
                    Image(systemName: "wand.and.stars")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                    Text(TroveL10n.t("visual_recipe.dock.title", fallback: "视觉配方"))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                }
                .fixedSize()

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(recipeStore.entries) { entry in
                            recipeEntryChip(entry)
                        }
                        let cleanText = recipeStore.textOverlay.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !cleanText.isEmpty {
                            HStack(spacing: 4) {
                                Text("+\"\(cleanText)\"")
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Button {
                                    recipeStore.textOverlay = ""
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 8.5, weight: .bold))
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(TroveL10n.t("action.clear", fallback: "清除"))
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Color.purple.opacity(0.14), in: Capsule())
                        }
                    }
                    .padding(.vertical, 1)
                }
                .frame(maxWidth: 380)

                Divider().frame(height: 16)
                VisualRecipePresets(app: appState, recipe: recipeStore)

                Button {
                    appState.runVisualRecipeSearch()
                } label: {
                    HStack(spacing: 4) {
                        if recipeStore.isSearching {
                            ProgressView()
                                .controlSize(.mini)
                        } else {
                            Image(systemName: "sparkles")
                                .font(.caption2.weight(.semibold))
                        }
                        Text(TroveL10n.t("visual_recipe.dock.run", fallback: "合成检索"))
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Color.accentColor, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(recipeStore.isSearching)
                .help(TroveL10n.t("visual_recipe.search_help", fallback: "按正向参考与负向排除组合检索全库最匹配素材"))

                Button {
                    recipeStore.clear()
                    if appState.activeSimilarityBanner != nil {
                        appState.clearSimilarityMode()
                    }
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help(TroveL10n.t("visual_recipe.clear_help", fallback: "清空视觉配方"))
                .accessibilityLabel(TroveL10n.t("visual_recipe.clear_help", fallback: "清空视觉配方"))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .troveGlassCapsule(interactive: true)
            .shadow(color: Color.black.opacity(0.14), radius: 14, y: 6)
        }
    }

    private func recipeEntryChip(_ entry: VisualRecipeEntry) -> some View {
        let isPos = entry.isPositive
        let tint: Color = isPos ? .accentColor : .orange
        return HStack(spacing: 5) {
            WarburgResonanceThumbView(thumbPath: entry.thumbPath)
                .frame(width: 22, height: 22)
                .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))

            Button {
                recipeStore.setSign(itemId: entry.itemId, positive: !isPos)
            } label: {
                Text(isPos ? "+" : "−")
                    .font(.caption.weight(.bold).monospaced())
                    .foregroundStyle(tint)
                    .frame(width: 14, height: 14)
                    .background(tint.opacity(0.16), in: Circle())
            }
            .buttonStyle(.plain)
            .help(TroveL10n.t("visual_recipe.dock.flip_sign_help", fallback: "点按切换正向参考（+）或负向排除（−）"))

            Button {
                let nextMag: Float = entry.magnitude < 0.75 ? 1.0 : (entry.magnitude < 1.25 ? 1.5 : 0.5)
                recipeStore.setMagnitude(itemId: entry.itemId, magnitude: nextMag)
            } label: {
                Text(String(format: "%.1f×", entry.magnitude))
                    .font(.caption2.monospacedDigit().weight(.medium))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help(TroveL10n.t("visual_recipe.dock.cycle_weight_help", fallback: "点按循环切换权重（0.5× / 1.0× / 1.5×）"))

            Button {
                recipeStore.removeEntry(itemId: entry.itemId)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(.secondary)
                    .frame(width: 14, height: 14)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(TroveL10n.f("visual_recipe.dock.remove_a11y", fallback: "移出参考项 %@", entry.displayName))
        }
        .padding(.leading, 4)
        .padding(.trailing, 6)
        .padding(.vertical, 3)
        .background(tint.opacity(0.10), in: Capsule())
        .overlay(
            Capsule()
                .strokeBorder(tint.opacity(0.28), lineWidth: 0.6)
                .allowsHitTesting(false)
        )
    }
}
