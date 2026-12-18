import AppKit
import SwiftUI

/// Hybrid Continuous + Magnetic-Anchor Photographic Tone & OKLCH Vectorscope Filter Workbench.
/// Zero `AnyView`, pure SwiftUI `Canvas`, native macOS Liquid Glass styling.
struct ToneOpticsFilterPopoverView: View {
    enum WorkbenchTab: String, CaseIterable, Identifiable {
        case tone
        case color

        var id: String { rawValue }

        var label: String {
            switch self {
            case .tone: return TroveL10n.t("tone.tab.tone", fallback: "影调")
            case .color: return TroveL10n.t("tone.tab.color", fallback: "色彩")
            }
        }
    }

    @ObservedObject var appState: AppState
    @ObservedObject var searchDSL: SearchDSLStore
    @ObservedObject var scentStore: FilterScentAndMUSStore
    let animationsEnabled: Bool
    let onExtractFromItem: (UInt32) -> Void
    let onDismiss: () -> Void

    @ViewState private var activeTab: WorkbenchTab = .tone
    @ViewState private var density = ToneOpticsDensitySnapshot()
    @ViewState private var selectedItemOptics: ItemToneOpticsInfo? = nil
    @ViewState private var isLoadingDensity: Bool = false
    @ViewState private var lockColorForSimilarTone: Bool = false
    @ViewState private var dragStartNorm: CGPoint? = nil
    @ViewState private var dragCurrentNorm: CGPoint? = nil

    private var hasAnyActive: Bool {
        appState.filters.toneOptics.isActive
            || appState.filters.colorHex != nil
            || !searchDSL.harmonyColorHexes.isEmpty
            || !appState.filters.excludedColorHexes.isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            headerRow

            if activeTab == .tone {
                toneMatrixSection
            } else {
                vectorscopeColorSection
            }

            toleranceAndSimilarFooter
        }
        .padding(12)
        .frame(width: 344)
        .troveGlassPanel(edge: .floating)
        .onAppear {
            if !appState.filters.toneOptics.hasToneFilter
                && (appState.filters.toneOptics.hasOpticsColorFilter || appState.filters.colorHex != nil)
            {
                activeTab = .color
            }
            refreshDensitySnapshot()
        }
        .troveOnChange(of: appState.libraryPath) {
            refreshDensitySnapshot()
        }
        .troveOnChange(of: appState.scope) {
            refreshDensitySnapshot()
        }
        .troveOnChange(of: appState.selectionState.primarySelectedIndex) {
            refreshDensitySnapshot()
        }
    }

    // MARK: - Header & Mode Switcher

    private var headerRow: some View {
        HStack(spacing: 8) {
            Picker("", selection: $activeTab) {
                ForEach(WorkbenchTab.allCases) { tab in
                    Text(tab.label).tag(tab)
                }
            }
            .troveTabPicker()
            .labelsHidden()
            .frame(width: 126)

            if density.totalCount > 0 {
                let exactPct = Int((Double(density.pixelExactCount) / Double(max(1, density.totalCount))) * 100.0)
                if exactPct < 98 && density.validCount > 0 {
                    Text(TroveL10n.f("tone.density.exact_progress_fmt", fallback: "精确 %lld%%", exactPct))
                        .font(.system(size: 10, weight: .medium, design: .rounded))
                        .foregroundStyle(.tertiary)
                }
            }

            Spacer(minLength: 4)

            if hasAnyActive {
                Button {
                    appState.filters.toneOptics.clearAll()
                    appState.filters.colorHex = nil
                    appState.searchDSL.clearHarmonyColors()
                    appState.filters.excludedColorHexes.removeAll()
                    appState.runQueryAndLayout()
                } label: {
                    Text(TroveL10n.t("tone.reset", fallback: "重置"))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Color.accentColor)
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: - Tab 1: 2D Photographic Tone Matrix & Continuous Heatmap

    private var toneMatrixSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                // Vertical axis labels (High / Mid / Low Key)
                VStack {
                    Text(TroveL10n.t("tone.axis.high", fallback: "高调"))
                    Spacer()
                    Text(TroveL10n.t("tone.axis.mid", fallback: "中调"))
                    Spacer()
                    Text(TroveL10n.t("tone.axis.low", fallback: "低调"))
                }
                .font(.system(size: 9.5, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 24, height: 186)

                VStack(spacing: 4) {
                    toneStarMapCanvas
                        .frame(width: 288, height: 186)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.8)
                        )

                    // Horizontal axis labels (Short / Medium / Long Contrast)
                    HStack {
                        Text(TroveL10n.t("tone.axis.short", fallback: "短调 · 柔"))
                        Spacer()
                        Text(TroveL10n.t("tone.axis.medium_span", fallback: "中跨度"))
                        Spacer()
                        Text(TroveL10n.t("tone.axis.long", fallback: "长调 · 硬"))
                    }
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 288)
                }
            }

            // Live continuous coordinate readout
            HStack(spacing: 6) {
                if let kr = appState.filters.toneOptics.keyRange,
                   let cr = appState.filters.toneOptics.contrastRange
                {
                    let label = appState.filters.toneOptics.exactMatchedToneCell?.shortLabel
                        ?? TroveL10n.t("tone.custom_region", fallback: "连续选区")
                    Text(
                        TroveL10n.f(
                            "tone.readout.range_fmt",
                            fallback: "%@ · 明暗 %lld–%lld%% · 反差 %lld–%lld%%",
                            label,
                            Int(kr.lowerBound.rounded()),
                            Int(kr.upperBound.rounded()),
                            Int(cr.lowerBound.rounded()),
                            Int(cr.upperBound.rounded())
                        )
                    )
                    .font(.system(size: 10.5, weight: .medium, design: .rounded))
                    .foregroundStyle(.primary)
                } else {
                    Text(TroveL10n.t("tone.hint.matrix", fallback: "点按九宫格精确筛选 · 拖拽拉选连续影调区间"))
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            // Special Tone Morphology capsules (Bimodal Full-Range & Lifted Matte Blacks)
            HStack(spacing: 6) {
                toneFeaturePill(
                    title: TroveL10n.t("tone.special.bimodal", fallback: "全长调 / 剪影"),
                    count: density.bimodalCount,
                    symbol: "circle.lefthalf.filled",
                    isSelected: appState.filters.toneOptics.bimodalOnly
                ) {
                    appState.filters.toneOptics.bimodalOnly.toggle()
                    appState.runQueryAndLayout()
                }

                toneFeaturePill(
                    title: TroveL10n.t("tone.special.black_lifted", fallback: "胶片抬黑"),
                    count: density.blackLiftedCount,
                    symbol: "aqi.medium",
                    isSelected: appState.filters.toneOptics.blackLiftedOnly
                ) {
                    appState.filters.toneOptics.blackLiftedOnly.toggle()
                    appState.runQueryAndLayout()
                }
            }
        }
    }

    private var toneStarMapCanvas: some View {
        GeometryReader { geo in
            let size = geo.size
            ZStack {
                Canvas { ctx, canvasSize in
                    let w = canvasSize.width
                    let h = canvasSize.height

                    // Subtle luminance gradient backdrop (bright top -> deep bottom)
                    let bgGrad = Gradient(colors: [
                        Color.white.opacity(0.11),
                        Color.gray.opacity(0.05),
                        Color.black.opacity(0.22),
                    ])
                    ctx.fill(
                        Path(CGRect(origin: .zero, size: canvasSize)),
                        with: .linearGradient(bgGrad, startPoint: .zero, endPoint: CGPoint(x: 0, y: h))
                    )

                    // Layer 1: Live 12x12 library density cloud
                    let maxCell = max(1, density.toneHeatmap12x12.max() ?? 1)
                    let cw = w / 12.0
                    let ch = h / 12.0
                    for row in 0..<12 {
                        for col in 0..<12 {
                            let cnt = density.toneHeatmap12x12[row * 12 + col]
                            if cnt <= 0 { continue }
                            let norm = sqrt(Double(cnt) / Double(maxCell))
                            let rect = CGRect(
                                x: CGFloat(col) * cw + 1,
                                y: CGFloat(row) * ch + 1,
                                width: max(2, cw - 2),
                                height: max(2, ch - 2)
                            )
                            ctx.fill(
                                Path(roundedRect: rect, cornerRadius: 3),
                                with: .color(Color.accentColor.opacity(0.08 + norm * 0.44))
                            )
                        }
                    }

                    // Layer 2: 3x3 Photographic Tone Grid lines & miniature histogram silhouettes
                    let xSplits: [CGFloat] = [0.38 * w, 0.68 * w]
                    let ySplits: [CGFloat] = [0.35 * h, 0.65 * h] // top = High (65..100), mid (35..65), bottom = Low (0..35)
                    for xs in xSplits {
                        var p = Path()
                        p.move(to: CGPoint(x: xs, y: 0))
                        p.addLine(to: CGPoint(x: xs, y: h))
                        ctx.stroke(p, with: .color(Color.primary.opacity(0.16)), lineWidth: 0.7)
                    }
                    for ys in ySplits {
                        var p = Path()
                        p.move(to: CGPoint(x: 0, y: ys))
                        p.addLine(to: CGPoint(x: w, y: ys))
                        ctx.stroke(p, with: .color(Color.primary.opacity(0.16)), lineWidth: 0.7)
                    }

                    // Draw miniature histogram silhouette + label + count inside each 3x3 cell
                    let colBounds: [(CGFloat, CGFloat)] = [(0, 0.38), (0.38, 0.68), (0.68, 1.0)]
                    let rowBounds: [(CGFloat, CGFloat)] = [(0, 0.35), (0.35, 0.65), (0.65, 1.0)]
                    let activeCell = appState.filters.toneOptics.exactMatchedToneCell
                    for cell in ToneGridCell.allCases {
                        let (x0f, x1f) = colBounds[cell.col]
                        let (y0f, y1f) = rowBounds[cell.row]
                        let cellRect = CGRect(
                            x: x0f * w,
                            y: y0f * h,
                            width: (x1f - x0f) * w,
                            height: (y1f - y0f) * h
                        )
                        let isExact = (activeCell == cell)
                        let bars = cell.silhouetteBars
                        let barAreaW = min(38, cellRect.width - 14)
                        let barAreaH: CGFloat = 14
                        let barStartX = cellRect.minX + 7
                        let barBaseY = cellRect.maxY - 8
                        let bw = barAreaW / CGFloat(bars.count)
                        for (bi, bh) in bars.enumerated() {
                            let rect = CGRect(
                                x: barStartX + CGFloat(bi) * bw + 0.5,
                                y: barBaseY - max(1.5, bh * barAreaH),
                                width: max(1.5, bw - 1.2),
                                height: max(1.5, bh * barAreaH)
                            )
                            ctx.fill(
                                Path(roundedRect: rect, cornerRadius: 0.8),
                                with: .color(Color.primary.opacity(isExact ? 0.55 : 0.22))
                            )
                        }

                        // Cell label & count
                        let cnt = density.toneGrid9[cell.gridIndex]
                        let titleText = Text(cell.shortLabel)
                            .font(.system(size: 10, weight: isExact ? .semibold : .medium))
                            .foregroundColor(isExact ? .primary : .secondary)
                        ctx.draw(
                            titleText,
                            at: CGPoint(x: cellRect.minX + 7, y: cellRect.minY + 7),
                            anchor: .topLeading
                        )
                        if cnt > 0 {
                            let cntText = Text(TroveFormat.count(cnt))
                                .font(.system(size: 9, weight: .medium, design: .rounded))
                                .foregroundColor(.secondary)
                            ctx.draw(
                                cntText,
                                at: CGPoint(x: cellRect.maxX - 6, y: cellRect.minY + 7),
                                anchor: .topTrailing
                            )
                        }
                    }

                    // Layer 3: Elastic tolerance halo + crisp active selection box
                    if let effK = appState.filters.toneOptics.effectiveKeyRange,
                       let effC = appState.filters.toneOptics.effectiveContrastRange,
                       appState.filters.toneOptics.tolerance != .strict
                    {
                        let haloRect = rectForToneRanges(key: effK, contrast: effC, in: canvasSize)
                        ctx.stroke(
                            Path(roundedRect: haloRect, cornerRadius: 5),
                            with: .color(Color.accentColor.opacity(0.42)),
                            style: StrokeStyle(lineWidth: 1.0, dash: [3, 3])
                        )
                    }

                    if let dragStart = dragStartNorm, let dragCur = dragCurrentNorm {
                        let r = CGRect(
                            x: min(dragStart.x, dragCur.x) * w,
                            y: min(dragStart.y, dragCur.y) * h,
                            width: max(8, abs(dragCur.x - dragStart.x) * w),
                            height: max(8, abs(dragCur.y - dragStart.y) * h)
                        )
                        ctx.fill(Path(roundedRect: r, cornerRadius: 5), with: .color(Color.accentColor.opacity(0.22)))
                        ctx.stroke(Path(roundedRect: r, cornerRadius: 5), with: .color(Color.accentColor), lineWidth: 1.8)
                    } else if let kr = appState.filters.toneOptics.keyRange,
                              let cr = appState.filters.toneOptics.contrastRange
                    {
                        let selRect = rectForToneRanges(key: kr, contrast: cr, in: canvasSize)
                        ctx.fill(Path(roundedRect: selRect, cornerRadius: 5), with: .color(Color.accentColor.opacity(0.16)))
                        ctx.stroke(Path(roundedRect: selRect, cornerRadius: 5), with: .color(Color.accentColor), lineWidth: 1.8)
                    }

                    // Layer 4: Selected photo live projection reticle
                    if let info = selectedItemOptics {
                        let px = CGFloat(info.contrast / 100.0) * w
                        let py = CGFloat(1.0 - info.key / 100.0) * h
                        let dotRect = CGRect(x: px - 4.5, y: py - 4.5, width: 9, height: 9)
                        ctx.fill(Path(ellipseIn: dotRect), with: .color(Color.orange))
                        ctx.stroke(Path(ellipseIn: dotRect), with: .color(Color.white), lineWidth: 1.4)
                    }
                }
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        let start = CGPoint(
                            x: max(0, min(1, value.startLocation.x / max(1, size.width))),
                            y: max(0, min(1, value.startLocation.y / max(1, size.height)))
                        )
                        let cur = CGPoint(
                            x: max(0, min(1, value.location.x / max(1, size.width))),
                            y: max(0, min(1, value.location.y / max(1, size.height)))
                        )
                        let dist = hypot(value.location.x - value.startLocation.x, value.location.y - value.startLocation.y)
                        if dist >= 10 {
                            dragStartNorm = start
                            dragCurrentNorm = cur
                        }
                    }
                    .onEnded { value in
                        let dist = hypot(value.location.x - value.startLocation.x, value.location.y - value.startLocation.y)
                        if dist < 10 {
                            // Discrete click on 3x3 cell (Shift extends selection box across adjacent cells!)
                            let nx = max(0, min(1, value.location.x / max(1, size.width)))
                            let ny = max(0, min(1, value.location.y / max(1, size.height)))
                            let keyPct = (1.0 - ny) * 100.0
                            let conPct = nx * 100.0
                            let cell = toneCellAt(keyPct: keyPct, contrastPct: conPct)
                            let extend = NSEvent.modifierFlags.contains(.shift)
                            appState.filters.toneOptics.selectToneCell(cell, extend: extend)
                        } else if let s = dragStartNorm, let e = dragCurrentNorm {
                            // Continuous freeform box selection
                            let kMin = (1.0 - max(s.y, e.y)) * 100.0
                            let kMax = (1.0 - min(s.y, e.y)) * 100.0
                            let cMin = min(s.x, e.x) * 100.0
                            let cMax = max(s.x, e.x) * 100.0
                            appState.filters.toneOptics.setToneBox(
                                keyMin: kMin, keyMax: kMax, contrastMin: cMin, contrastMax: cMax
                            )
                        }
                        dragStartNorm = nil
                        dragCurrentNorm = nil
                        appState.runQueryAndLayout()
                    }
            )
        }
    }

    private func rectForToneRanges(key: ClosedRange<Double>, contrast: ClosedRange<Double>, in size: CGSize) -> CGRect {
        let x0 = CGFloat(contrast.lowerBound / 100.0) * size.width
        let x1 = CGFloat(contrast.upperBound / 100.0) * size.width
        let y0 = CGFloat(1.0 - key.upperBound / 100.0) * size.height
        let y1 = CGFloat(1.0 - key.lowerBound / 100.0) * size.height
        return CGRect(x: x0 + 0.8, y: y0 + 0.8, width: max(6, x1 - x0 - 1.6), height: max(6, y1 - y0 - 1.6))
    }

    private func toneCellAt(keyPct: Double, contrastPct: Double) -> ToneGridCell {
        let row: Int = keyPct >= 65 ? 0 : (keyPct > 35 ? 1 : 2)
        let col: Int = contrastPct < 38 ? 0 : (contrastPct <= 68 ? 1 : 2)
        switch (row, col) {
        case (0, 0): return .highShort
        case (0, 1): return .highMid
        case (0, 2): return .highLong
        case (1, 0): return .midShort
        case (1, 1): return .midMid
        case (1, 2): return .midLong
        case (2, 0): return .lowShort
        case (2, 1): return .lowMid
        default: return .lowLong
        }
    }

    // MARK: - Tab 2: Interactive OKLCH Vectorscope & Split-Tone Controls

    private var vectorscopeColorSection: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .center, spacing: 10) {
                vectorscopeCanvas
                    .frame(width: 176, height: 176)

                VStack(alignment: .leading, spacing: 7) {
                    Text(TroveL10n.t("tone.vectorscope.title", fallback: "OKLCH 矢量示波器"))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.primary)

                    if let h = appState.filters.toneOptics.hueCenterDeg {
                        let span = Int(appState.filters.toneOptics.hueHalfSpanDeg.rounded())
                        Text(TroveL10n.f("tone.vectorscope.hue_fmt", fallback: "色相 %lld° ±%lld°", Int(h.rounded()) % 360, span))
                            .font(.system(size: 10.5, weight: .medium, design: .rounded))
                            .foregroundStyle(.primary)

                        VStack(alignment: .leading, spacing: 2) {
                            Text(TroveL10n.t("tone.vectorscope.span", fallback: "色相扇区宽度"))
                                .font(.system(size: 9.5))
                                .foregroundStyle(.secondary)
                            Slider(
                                value: Binding(
                                    get: { appState.filters.toneOptics.hueHalfSpanDeg },
                                    set: { newVal in
                                        appState.filters.toneOptics.hueHalfSpanDeg = newVal
                                        appState.runQueryAndLayout()
                                    }
                                ),
                                in: 8...68,
                                step: 2
                            )
                            .controlSize(.mini)
                        }
                    } else if appState.filters.toneOptics.matchedChromaBand == .achromatic {
                        Text(TroveL10n.t("tone.vectorscope.bw_active", fallback: "已选：黑白 / 无彩核心"))
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(.primary)
                    } else {
                        Text(TroveL10n.t("tone.vectorscope.hint", fallback: "圆心黑白 · 中环淡雅 · 外环浓郁 · 点按或拖拽选区"))
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    // Quick temperature axis pills
                    VStack(alignment: .leading, spacing: 3) {
                        Text(TroveL10n.t("tone.temp.label", fallback: "色温倾向"))
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundStyle(.secondary)
                        HStack(spacing: 4) {
                            ForEach(ColorTempBand.allCases) { band in
                                let isSel = appState.filters.toneOptics.tempBand == band
                                Button {
                                    appState.filters.toneOptics.tempBand = isSel ? nil : band
                                    appState.runQueryAndLayout()
                                } label: {
                                    Text(band.label)
                                        .font(.system(size: 10, weight: isSel ? .semibold : .medium))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 3)
                                        .background(
                                            Capsule().fill(isSel ? band.tintColor.opacity(0.24) : Color.primary.opacity(0.06))
                                        )
                                        .overlay(
                                            Capsule().strokeBorder(isSel ? band.tintColor : Color.primary.opacity(0.10), lineWidth: 0.8)
                                        )
                                }
                                .buttonStyle(.plain)
                                .help("\(band.label) · \(TroveFormat.count(density.count(for: band)))")
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            // Chroma tier pills (Achromatic / Muted / Natural / Vivid)
            HStack(spacing: 5) {
                ForEach(ColorChromaBand.allCases) { band in
                    let isSel = appState.filters.toneOptics.matchedChromaBand == band
                    let cnt = density.count(for: band)
                    Button {
                        if isSel {
                            appState.filters.toneOptics.chromaRange = nil
                        } else {
                            appState.filters.toneOptics.chromaRange = band.chromaRange
                            if band == .achromatic {
                                appState.filters.toneOptics.hueCenterDeg = nil
                            }
                        }
                        appState.runQueryAndLayout()
                    } label: {
                        HStack(spacing: 3) {
                            Text(band.label)
                                .font(.system(size: 10, weight: isSel ? .semibold : .medium))
                            if cnt > 0 {
                                Text(TroveFormat.count(cnt))
                                    .font(.system(size: 9, design: .rounded))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(isSel ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.05))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(isSel ? Color.accentColor : Color.primary.opacity(0.10), lineWidth: 0.8)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }

            // Split-Toning presets (Teal & Orange / Cool Shadow / Warm Highlight / Duotone)
            VStack(alignment: .leading, spacing: 4) {
                Text(TroveL10n.t("tone.split.section_title", fallback: "分离色调（暗部 / 高光）"))
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
                HStack(spacing: 5) {
                    ForEach(SplitTonePreset.allCases) { preset in
                        let isSel = appState.filters.toneOptics.splitTone == preset
                        let pair = preset.swatchPair
                        Button {
                            appState.filters.toneOptics.splitTone = isSel ? nil : preset
                            appState.runQueryAndLayout()
                        } label: {
                            HStack(spacing: 4) {
                                HStack(spacing: -3) {
                                    Circle().fill(pair.0).frame(width: 8, height: 8)
                                    Circle().fill(pair.1).frame(width: 8, height: 8)
                                }
                                Text(preset.label)
                                    .font(.system(size: 10, weight: isSel ? .semibold : .medium))
                                    .lineLimit(1)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 4)
                            .padding(.horizontal, 4)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(isSel ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.05))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .strokeBorder(isSel ? Color.accentColor : Color.primary.opacity(0.10), lineWidth: 0.8)
                            )
                        }
                        .buttonStyle(.plain)
                        .help("\(preset.label) · \(TroveFormat.count(density.count(for: preset)))")
                    }
                }
            }

            Divider().opacity(0.45)

            // Compact compatibility strip: classic 9-swatch quick include / Shift-harmony / right-click exclude
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 2) {
                    let maxColor = max(1, scentStore.maxColorCount)
                    ForEach(PaletteFilterPreset.presets) { preset in
                        let isPrimary = appState.filters.colorHex == preset.hex
                        let isHarmony = searchDSL.harmonyColorHexes.contains(where: { $0.caseInsensitiveCompare(preset.hex) == .orderedSame })
                        let isSel = isPrimary || isHarmony
                        let isExcl = appState.filters.excludedColorHexes.contains(where: { $0.caseInsensitiveCompare(preset.hex) == .orderedSame })
                        let cnt = scentStore.colorCounts[preset.hex]
                        let ratio: Double? = cnt.map { min(1.0, Double($0) / Double(maxColor)) }
                        FilterColorSwatchButton(
                            color: preset.color,
                            isSelected: isSel,
                            isExcluded: isExcl,
                            useDarkCheckmark: preset.id == "yellow",
                            animationsEnabled: animationsEnabled,
                            scentRatio: ratio,
                            scentCount: cnt,
                            accessibilityLabelText: preset.label,
                            helpText: TroveL10n.f("filterbar.color.help_dual", fallback: "%@（点按筛选 · ⇧点按叠加配色 · 右键 / ⌥ 排除）", preset.label),
                            onInclude: {
                                if NSEvent.modifierFlags.contains(.shift), appState.filters.colorHex != nil {
                                    appState.searchDSL.toggleHarmonyColor(preset.hex, primaryHex: appState.filters.colorHex)
                                } else if isHarmony {
                                    appState.searchDSL.removeHarmonyColor(preset.hex)
                                } else {
                                    appState.filters.toggleIncludeColor(preset.hex)
                                    if appState.filters.colorHex == nil {
                                        appState.searchDSL.clearHarmonyColors()
                                    } else {
                                        appState.searchDSL.removeHarmonyColor(preset.hex)
                                    }
                                }
                                appState.runQueryAndLayout()
                            },
                            onExclude: {
                                TroveHaptics.perform(.cullDecision)
                                appState.searchDSL.removeHarmonyColor(preset.hex)
                                appState.filters.toggleExcludeColor(preset.hex)
                                appState.runQueryAndLayout()
                            }
                        )
                    }
                }

                FilterColorHarmonyFooter(
                    appState: appState,
                    searchDSL: searchDSL,
                    selectionState: appState.selectionState,
                    harmonyHexes: searchDSL.harmonyColorHexes,
                    onExtractFromItem: onExtractFromItem
                )
            }
        }
    }

    private var vectorscopeCanvas: some View {
        GeometryReader { geo in
            let size = geo.size
            let radius = min(size.width, size.height) * 0.47
            let center = CGPoint(x: size.width * 0.5, y: size.height * 0.5)

            Canvas { ctx, _ in
                // Layer 1: OKLCH polar sectors (36 hue slices x 3 chroma rings + neutral core)
                let ringStops: [(CGFloat, CGFloat, Double)] = [
                    (0.18, 0.46, 20.0), // Muted / Morandi
                    (0.46, 0.74, 44.0), // Natural
                    (0.74, 1.00, 78.0), // Vivid
                ]
                let slices = 36
                let stepDeg = 360.0 / Double(slices)
                for s in 0..<slices {
                    let h0 = Double(s) * stepDeg
                    let h1 = h0 + stepDeg + 0.6
                    let hMid = h0 + stepDeg * 0.5
                    for (rIn, rOut, cPct) in ringStops {
                        var wedge = Path()
                        wedge.addArc(center: center, radius: radius * rOut, startAngle: .degrees(h0 - 90), endAngle: .degrees(h1 - 90), clockwise: false)
                        wedge.addArc(center: center, radius: radius * rIn, startAngle: .degrees(h1 - 90), endAngle: .degrees(h0 - 90), clockwise: true)
                        wedge.closeSubpath()
                        let col = TroveOKLCHHelper.color(l: 0.66, chromaPct: cPct, hueDeg: hMid)
                        ctx.fill(wedge, with: .color(col.opacity(0.42)))
                    }
                }

                // Achromatic center core
                let coreR = radius * 0.18
                let coreRect = CGRect(x: center.x - coreR, y: center.y - coreR, width: coreR * 2, height: coreR * 2)
                ctx.fill(Path(ellipseIn: coreRect), with: .color(Color.gray.opacity(0.32)))

                // Layer 2: Live 12x4 library Vectorscope density cloud
                let maxV = max(1, density.vectorscope12x4.max() ?? 1)
                for sector in 0..<12 {
                    let h0 = Double(sector) * 30.0
                    let h1 = h0 + 30.0
                    for ring in 1..<4 {
                        let cnt = density.vectorscope12x4[sector * 4 + ring]
                        if cnt <= 0 { continue }
                        let norm = sqrt(Double(cnt) / Double(maxV))
                        let rIn = radius * (ring == 1 ? 0.20 : (ring == 2 ? 0.48 : 0.76))
                        let rOut = radius * (ring == 1 ? 0.44 : (ring == 2 ? 0.72 : 0.98))
                        var wPath = Path()
                        wPath.addArc(center: center, radius: rOut, startAngle: .degrees(h0 - 90), endAngle: .degrees(h1 - 90), clockwise: false)
                        wPath.addArc(center: center, radius: rIn, startAngle: .degrees(h1 - 90), endAngle: .degrees(h0 - 90), clockwise: true)
                        wPath.closeSubpath()
                        ctx.fill(wPath, with: .color(Color.white.opacity(0.10 + norm * 0.45)))
                    }
                }

                // Concentric chroma guide rings
                for frac in [CGFloat(0.18), 0.46, 0.74, 1.0] {
                    let rr = radius * frac
                    ctx.stroke(
                        Path(ellipseIn: CGRect(x: center.x - rr, y: center.y - rr, width: rr * 2, height: rr * 2)),
                        with: .color(Color.primary.opacity(frac == 1.0 ? 0.22 : 0.12)),
                        lineWidth: 0.7
                    )
                }

                // Magnetic anchor dots (12 hues on mid ring + center core)
                for s in 0..<12 {
                    let deg = Double(s) * 30.0 + 15.0
                    let rad = (deg - 90.0) * .pi / 180.0
                    let pt = CGPoint(x: center.x + cos(rad) * radius * 0.60, y: center.y + sin(rad) * radius * 0.60)
                    ctx.fill(
                        Path(ellipseIn: CGRect(x: pt.x - 1.8, y: pt.y - 1.8, width: 3.6, height: 3.6)),
                        with: .color(Color.primary.opacity(0.32))
                    )
                }

                // Layer 3: Active continuous OKLCH sector selection (plus tolerance halo)
                if let hCenter = appState.filters.toneOptics.hueCenterDeg {
                    let half = appState.filters.toneOptics.hueHalfSpanDeg
                    let cRange = appState.filters.toneOptics.chromaRange ?? (7...100)
                    let rIn = radius * CGFloat(max(0.18, 0.18 + (cRange.lowerBound / 100.0) * 0.82))
                    let rOut = radius * CGFloat(min(1.0, 0.18 + (cRange.upperBound / 100.0) * 0.82))

                    if appState.filters.toneOptics.tolerance != .strict {
                        let padH = appState.filters.toneOptics.tolerance.huePadDeg
                        var halo = Path()
                        halo.addArc(center: center, radius: min(radius, rOut + 3), startAngle: .degrees(hCenter - half - padH - 90), endAngle: .degrees(hCenter + half + padH - 90), clockwise: false)
                        halo.addArc(center: center, radius: max(coreR, rIn - 3), startAngle: .degrees(hCenter + half + padH - 90), endAngle: .degrees(hCenter - half - padH - 90), clockwise: true)
                        halo.closeSubpath()
                        ctx.stroke(halo, with: .color(Color.primary.opacity(0.45)), style: StrokeStyle(lineWidth: 1.0, dash: [3, 3]))
                    }

                    var sel = Path()
                    sel.addArc(center: center, radius: rOut, startAngle: .degrees(hCenter - half - 90), endAngle: .degrees(hCenter + half - 90), clockwise: false)
                    sel.addArc(center: center, radius: rIn, startAngle: .degrees(hCenter + half - 90), endAngle: .degrees(hCenter - half - 90), clockwise: true)
                    sel.closeSubpath()
                    ctx.fill(sel, with: .color(Color.white.opacity(0.24)))
                    ctx.stroke(sel, with: .color(Color.white), lineWidth: 1.8)
                } else if appState.filters.toneOptics.matchedChromaBand == .achromatic {
                    ctx.stroke(Path(ellipseIn: coreRect), with: .color(Color.accentColor), lineWidth: 2.0)
                }

                // Layer 4: Selected item live projection dot on Vectorscope
                if let info = selectedItemOptics {
                    let pt: CGPoint = {
                        if let h = info.hue, !info.achromatic {
                            let rFrac = 0.18 + min(1.0, info.chroma / 100.0) * 0.82
                            let rad = (h - 90.0) * .pi / 180.0
                            return CGPoint(x: center.x + cos(rad) * radius * rFrac, y: center.y + sin(rad) * radius * rFrac)
                        }
                        return center
                    }()
                    let dot = CGRect(x: pt.x - 4.5, y: pt.y - 4.5, width: 9, height: 9)
                    ctx.fill(Path(ellipseIn: dot), with: .color(ItemToneOpticsInfo.swiftColor(info.accentRgb)))
                    ctx.stroke(Path(ellipseIn: dot), with: .color(Color.white), lineWidth: 1.5)
                }
            }
            .contentShape(Circle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onEnded { value in
                        let dx = value.location.x - center.x
                        let dy = value.location.y - center.y
                        let distFrac = min(1.0, hypot(dx, dy) / max(1, radius))
                        if distFrac < 0.19 {
                            // Core click -> Achromatic / B&W toggle
                            if appState.filters.toneOptics.matchedChromaBand == .achromatic {
                                appState.filters.toneOptics.chromaRange = nil
                            } else {
                                appState.filters.toneOptics.hueCenterDeg = nil
                                appState.filters.toneOptics.chromaRange = 0...7
                            }
                        } else {
                            var deg = atan2(dy, dx) * 180.0 / .pi + 90.0
                            if deg < 0 { deg += 360.0 }
                            // Gentle magnetic snap within 4.5° of 12 anchor centers (15°, 45°, ...)
                            let nearestAnchor = floor(deg / 30.0) * 30.0 + 15.0
                            let snappedHue = abs(deg - nearestAnchor) < 4.5 ? nearestAnchor : deg
                            let chromaPct = max(8.0, min(100.0, ((distFrac - 0.18) / 0.82) * 100.0))
                            appState.filters.toneOptics.setVectorscopeSelection(hueDeg: snappedHue, chromaPct: chromaPct)
                        }
                        appState.runQueryAndLayout()
                    }
            )
        }
    }

    // MARK: - Shared Tolerance & 1D-EMD Similar Tone Footer

    private var toleranceAndSimilarFooter: some View {
        VStack(alignment: .leading, spacing: 7) {
            Divider().opacity(0.45)

            HStack(spacing: 8) {
                Text(TroveL10n.t("tone.tol.title", fallback: "边界宽容度"))
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)

                Spacer()

                Picker("", selection: Binding(
                    get: { appState.filters.toneOptics.tolerance },
                    set: { newTol in
                        appState.filters.toneOptics.tolerance = newTol
                        if appState.filters.toneOptics.isActive {
                            appState.runQueryAndLayout()
                        }
                    }
                )) {
                    ForEach(ToneColorTolerance.allCases) { tol in
                        Text(tol.label).tag(tol)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 156)
            }

            if let selIdx = appState.selectionState.primarySelectedIndex {
                HStack(spacing: 6) {
                    Button {
                        appState.findSimilarTone(itemIdx: selIdx, lockColor: lockColorForSimilarTone)
                        onDismiss()
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "chart.bar.xaxis")
                                .font(.system(size: 10.5, weight: .semibold))
                            Text(TroveL10n.t("tone.similar.action", fallback: "按选中样片找同影调"))
                                .font(.system(size: 11, weight: .medium))
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(
                            Capsule().fill(Color.accentColor.opacity(0.14))
                        )
                        .overlay(
                            Capsule().strokeBorder(Color.accentColor.opacity(0.35), lineWidth: 0.8)
                        )
                    }
                    .buttonStyle(.plain)

                    Spacer()

                    Toggle(isOn: $lockColorForSimilarTone) {
                        Text(TroveL10n.t("tone.similar.lock_color", fallback: "锁色调"))
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                }
            }
        }
    }

    // MARK: - Helper Views & Density Refresh

    private func toneFeaturePill(
        title: String,
        count: Int,
        symbol: String,
        isSelected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: symbol)
                    .font(.system(size: 10, weight: .medium))
                Text(title)
                    .font(.system(size: 10.5, weight: isSelected ? .semibold : .medium))
                Spacer(minLength: 2)
                if count > 0 {
                    Text(TroveFormat.count(count))
                        .font(.system(size: 9.5, design: .rounded))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(isSelected ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.05))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(isSelected ? Color.accentColor : Color.primary.opacity(0.10), lineWidth: 0.8)
            )
        }
        .buttonStyle(.plain)
    }

    private func refreshDensitySnapshot() {
        guard let lib = appState.libHandle else { return }
        let selIdx = appState.selectionState.primarySelectedIndex
        // Prepare current scope filters WITHOUT tone/color so the density cloud shows the full scope distribution!
        var baseFilters = appState.filters
        baseFilters.toneOptics.clearAll()
        baseFilters.colorHex = nil
        baseFilters.excludedColorHexes.removeAll()
        let baseConds = baseFilters.buildConditionsJSON(extraSmartFolderConditions: nil)
        let prepared = appState.prepareScopeQuery(
            baseQ: appState.searchText,
            lib: lib,
            applyActiveWhitelist: false,
            overrideFilters: baseFilters
        )

        isLoadingDensity = true
        Task.detached(priority: .userInitiated) {
            let result = lib.queryToneOpticsDensity(
                q: prepared.fullQ.isEmpty ? nil : prepared.fullQ,
                folder: prepared.folderArg,
                tag: prepared.tagArg,
                ext: prepared.extArg,
                idWhitelist: prepared.orderedWhitelist,
                idBlacklist: prepared.excludedIds,
                baseConditionsJSON: baseConds,
                selectedItemIdx: selIdx,
                includeDeleted: prepared.deletedOnly,
                deletedOnly: prepared.deletedOnly,
                unfiled: prepared.unfiled,
                untagged: prepared.untagged,
                missing: prepared.missing
            )
            await MainActor.run {
                if let result {
                    self.density = result.density
                    self.selectedItemOptics = result.selectedOptics
                }
                self.isLoadingDensity = false
            }
        }
    }
}

// MARK: - Single-Item Inspector Photographic Tone Diagnosis Card

struct InspectorToneDiagnosisStrip: View {
    @ObservedObject var appState: AppState
    let itemIdx: UInt32
    let onNavigate: () -> Void

    @ViewState private var optics: ItemToneOpticsInfo? = nil

    var body: some View {
        Group {
            if let info = optics {
                VStack(alignment: .leading, spacing: 6) {
                    // Top row: Tone class button + Key / Contrast metrics + 1D-EMD Similar Tone action
                    HStack(spacing: 5) {
                        Button {
                            onNavigate()
                            appState.filters.toneOptics.selectToneCell(info.toneCell, extend: false)
                            appState.showFilterBar = true
                            appState.runQueryAndLayout()
                        } label: {
                            HStack(spacing: 3.5) {
                                Image(systemName: "circle.lefthalf.filled")
                                    .font(.system(size: 9, weight: .semibold))
                                Text(info.toneCell.shortLabel)
                                    .font(.system(size: 10.5, weight: .semibold))
                            }
                            .padding(.horizontal, 6.5)
                            .padding(.vertical, 2.5)
                            .background(Color.accentColor.opacity(0.14), in: Capsule())
                            .foregroundStyle(Color.accentColor)
                        }
                        .buttonStyle(.plain)
                        .help(TroveL10n.t("tone.inspector.filter_cell_help", fallback: "点按按此影调筛选素材"))

                        Text(
                            TroveL10n.f(
                                "tone.inspector.metrics_fmt",
                                fallback: "明暗 %lld%% · 反差 %lld%%",
                                Int(info.key.rounded()),
                                Int(info.contrast.rounded())
                            )
                        )
                        .font(.system(size: 10, weight: .medium, design: .rounded))
                        .foregroundStyle(.secondary)

                        Spacer(minLength: 2)

                        Button {
                            onNavigate()
                            appState.findSimilarTone(itemIdx: itemIdx, lockColor: false)
                        } label: {
                            HStack(spacing: 3) {
                                Image(systemName: "chart.bar.xaxis")
                                    .font(.system(size: 9, weight: .medium))
                                Text(TroveL10n.t("tone.inspector.find_similar", fallback: "同影调"))
                                    .font(.system(size: 10, weight: .medium))
                            }
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2.5)
                            .background(Color.primary.opacity(0.06), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .help(TroveL10n.t("tone.inspector.find_similar_help", fallback: "按 1D-EMD 直方图曲线查找相近影调素材"))
                    }

                    // Mini 16-bin luminance histogram bar
                    Canvas { ctx, size in
                        let maxV = max(1, info.hist16.max() ?? 1)
                        let bw = size.width / 16.0
                        for i in 0..<16 {
                            let hFrac = CGFloat(info.hist16[i]) / CGFloat(maxV)
                            let bh = max(1.5, hFrac * (size.height - 2))
                            let rect = CGRect(
                                x: CGFloat(i) * bw + 0.6,
                                y: size.height - bh,
                                width: max(1.5, bw - 1.2),
                                height: bh
                            )
                            let luma = 0.25 + (Double(i) / 15.0) * 0.65
                            ctx.fill(
                                Path(roundedRect: rect, cornerRadius: 1.0),
                                with: .color(Color.primary.opacity(0.20 + luma * 0.45))
                            )
                        }
                    }
                    .frame(height: 22)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 3)
                    .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 6, style: .continuous))

                    // Bottom row: 3-zone Split-Tone dots (Shadow / Mid / Highlight) + tags (Lifted / Bimodal / Split)
                    HStack(spacing: 6) {
                        HStack(spacing: 3) {
                            Text(TroveL10n.t("tone.inspector.zones", fallback: "暗/中/亮"))
                                .font(.system(size: 9.5))
                                .foregroundStyle(.tertiary)
                            Circle()
                                .fill(ItemToneOpticsInfo.swiftColor(info.shadowRgb))
                                .frame(width: 8, height: 8)
                                .overlay(Circle().strokeBorder(Color.primary.opacity(0.2), lineWidth: 0.5))
                            Circle()
                                .fill(ItemToneOpticsInfo.swiftColor(info.midRgb))
                                .frame(width: 8, height: 8)
                                .overlay(Circle().strokeBorder(Color.primary.opacity(0.2), lineWidth: 0.5))
                            Circle()
                                .fill(ItemToneOpticsInfo.swiftColor(info.highlightRgb))
                                .frame(width: 8, height: 8)
                                .overlay(Circle().strokeBorder(Color.primary.opacity(0.2), lineWidth: 0.5))
                        }

                        if info.blackLifted {
                            Text(TroveL10n.t("tone.special.black_lifted", fallback: "胶片抬黑"))
                                .font(.system(size: 9.5, weight: .medium))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1.5)
                                .background(Color.primary.opacity(0.06), in: Capsule())
                        }
                        if info.bimodal {
                            Text(TroveL10n.t("tone.special.bimodal_short", fallback: "双峰全长"))
                                .font(.system(size: 9.5, weight: .medium))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1.5)
                                .background(Color.primary.opacity(0.06), in: Capsule())
                        }
                        if let sp = SplitTonePreset(rawValue: info.splitTone) {
                            Text(sp.label)
                                .font(.system(size: 9.5, weight: .medium))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1.5)
                                .background(Color.primary.opacity(0.06), in: Capsule())
                        }

                        Spacer(minLength: 0)
                    }
                }
                .padding(.top, 4)
            }
        }
        .onAppear { loadOptics() }
        .troveOnChange(of: itemIdx) { loadOptics() }
    }

    private func loadOptics() {
        optics = appState.libHandle?.inspectToneOptics(itemIdx: itemIdx)
    }
}
