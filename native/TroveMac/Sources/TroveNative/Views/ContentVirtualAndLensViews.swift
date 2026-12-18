import AppKit
import SwiftUI

// MARK: - Workspace Lens Layer-2 Context Strip & Virtual Asset Creation Sheet

private struct AudioStripLensTopBarView: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var searchDSL: SearchDSLStore
    @ObservedObject private var audioEngine = AmbientAudioEngine.shared
    let maxWidth: CGFloat

    init(appState: AppState, maxWidth: CGFloat) {
        self.appState = appState
        self._searchDSL = ObservedObject(wrappedValue: appState.searchDSL)
        self.maxWidth = maxWidth
    }

    private var activeBPMSummary: String? {
        let matches = appState.searchText
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)
            .filter { tok in
                let low = tok.lowercased()
                guard low.hasPrefix("bpm") else { return false }
                let rest = low.dropFirst(3)
                return rest.hasPrefix(":") || rest.hasPrefix("=") || rest.hasPrefix(">") || rest.hasPrefix("<")
            }
        guard !matches.isEmpty else { return nil }
        if matches.count == 1 { return matches[0] }
        return "BPM(\(matches.count))"
    }

    private func replaceBPMTokens(with replacements: [String]) {
        var kept = appState.searchText
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)
            .filter { tok in
                let low = tok.lowercased()
                guard low.hasPrefix("bpm") else { return true }
                let rest = low.dropFirst(3)
                return !(rest.hasPrefix(":") || rest.hasPrefix("=") || rest.hasPrefix(">") || rest.hasPrefix("<"))
            }
        kept.append(contentsOf: replacements)
        appState.searchText = kept.joined(separator: " ")
        appState.runQueryAndLayout()
    }

    private var hasStemsFilter: Bool {
        appState.filters.requiredTraits.contains("audio_stems")
    }

    var body: some View {
        let bpmSummary = activeBPMSummary
        let hoverAuditionOn = appState.displayOptions.enableAudioHoverPreview

        HStack(spacing: 7) {
            Image(systemName: "waveform.path.ecg")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(.pink)
                .fixedSize()

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 7) {
                    if maxWidth >= 560 {
                        Text(TroveL10n.t("lens.audio_strip", fallback: "声波条带"))
                            .font(.system(size: 12, weight: .semibold))
                            .lineLimit(1)
                            .fixedSize()

                        Divider().frame(height: 16)
                    }

                    // Quick BPM filter menu
                    Menu {
                        Button(TroveL10n.t("filter.audio.bpm_all", fallback: "不限 BPM")) {
                            replaceBPMTokens(with: [])
                        }
                        Button("< 90 BPM") { replaceBPMTokens(with: ["bpm<90"]) }
                        Button("90 – 115 BPM") { replaceBPMTokens(with: ["bpm>=90", "bpm<=115"]) }
                        Button("115 – 130 BPM") { replaceBPMTokens(with: ["bpm>=115", "bpm<=130"]) }
                        Button("130 – 160 BPM") { replaceBPMTokens(with: ["bpm>=130", "bpm<=160"]) }
                        Button("≥ 160 BPM") { replaceBPMTokens(with: ["bpm>=160"]) }
                    } label: {
                        audioChip(
                            icon: "metronome",
                            title: bpmSummary ?? "BPM",
                            isActive: bpmSummary != nil
                        )
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help(TroveL10n.t("audio.lens.bpm_help", fallback: "按 BPM 速度区间快速筛选音频"))

                    // Quick Has Stems filter toggle
                    Button {
                        if hasStemsFilter {
                            appState.filters.requiredTraits.removeAll { $0 == "audio_stems" }
                        } else {
                            appState.filters.requiredTraits.append("audio_stems")
                        }
                        appState.runQueryAndLayout()
                    } label: {
                        audioChip(
                            icon: "slider.vertical.3",
                            title: TroveL10n.t("filter.audio.stems", fallback: "Stems"),
                            isActive: hasStemsFilter
                        )
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                    .help(TroveL10n.t("audio.lens.stems_help", fallback: "仅显示包含多轨 Stems 分轨的音频"))

                    Divider().frame(height: 16)

                    // Loop audition toggle
                    Button {
                        audioEngine.toggleLoop()
                    } label: {
                        audioChip(
                            icon: "repeat",
                            title: TroveL10n.t("audio.lens.loop", fallback: "循环"),
                            isActive: audioEngine.loopEnabled
                        )
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                    .help(TroveL10n.t("audio.lens.loop_help", fallback: "开启或关闭音频试听循环播放"))

                    // Hover-audition toggle
                    Button {
                        var next = appState.displayOptions
                        next.enableAudioHoverPreview.toggle()
                        appState.updateDisplayOptions(next, relayout: false)
                    } label: {
                        audioChip(
                            icon: hoverAuditionOn ? "speaker.wave.2.fill" : "speaker.slash",
                            title: TroveL10n.t("audio.lens.hover_audition", fallback: "悬停试听"),
                            isActive: hoverAuditionOn
                        )
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                    .help(TroveL10n.t("audio.lens.hover_audition_help", fallback: "开启或关闭鼠标悬停音频快速试听"))
                }
                .padding(.vertical, 1)
            }
            .frame(minWidth: 0, maxWidth: .infinity)

            TroveGlassPillButton(
                title: maxWidth < 520
                    ? TroveL10n.t("lens.back_to_mixed", fallback: "混排")
                    : TroveL10n.t("lens.return_mixed", fallback: "返回混排墙"),
                style: .subtle,
                compact: true
            ) {
                appState.setWorkspaceLens(.mixedWall)
            }
            .fixedSize()
        }
        .padding(.horizontal, 10)
        .frame(height: TroveGlassTokens.toolbarPillHeight)
        .frame(maxWidth: maxWidth)
        .troveGlassCapsule(interactive: true)
    }

    private func audioChip(icon: String, title: String, isActive: Bool) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: 10.5, weight: .semibold))
            Text(title)
                .font(.system(size: 11, weight: isActive ? .semibold : .medium))
                .lineLimit(1)
        }
        .foregroundStyle(isActive ? Color.accentColor : Color.primary.opacity(0.86))
        .padding(.horizontal, 8)
        .padding(.vertical, 3.5)
        .background(
            isActive ? TroveGlassTokens.rowSelectedFill : TroveGlassTokens.controlSurfaceFill,
            in: Capsule()
        )
        .overlay(
            Capsule()
                .strokeBorder(
                    isActive ? TroveGlassTokens.rowSelectedBorder : TroveGlassTokens.specularBorder,
                    lineWidth: 0.6
                )
        )
    }
}

struct WorkspaceLensContextStrip: View {
    let appState: AppState
    @ObservedObject var lensState: WorkspaceLensState
    let maxWidth: CGFloat

    var body: some View {
        // Active specialized lens control bars ALWAYS take precedence over non-blocking lens suggestions
        // (keeps <= 2 top glass layers and fixes ROUTE-05 where suggestedLens masked active Font/LUT/Video bars).
        if lensState.resolvedLens == .fontTryoutWall {
            FontLensTopBarView(
                appState: appState,
                fontLens: appState.fontLensState,
                lensState: lensState,
                maxWidth: maxWidth
            )
        } else if lensState.resolvedLens == .lutFilterWall {
            LUTLensTopBarView(
                appState: appState,
                lutLens: appState.lutLensState,
                lensState: lensState,
                maxWidth: maxWidth
            )
        } else if lensState.resolvedLens == .videoWall {
            VideoLensTopBarView(
                appState: appState,
                videoLens: appState.videoLensState,
                lensState: lensState,
                maxWidth: maxWidth
            )
        } else if lensState.resolvedLens == .audioStrip {
            AudioStripLensTopBarView(
                appState: appState,
                maxWidth: maxWidth
            )
        } else if let suggested = lensState.suggestedLens {
            HStack(spacing: 8) {
                Image(systemName: suggested.sfSymbol)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                Text(TroveL10n.f("lens.suggest.prompt", fallback: "当前目录以同类素材为主，推荐切换至「%@」视角", suggested.displayName))
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(-1)
                TroveGlassPillButton(
                    title: TroveL10n.t("lens.suggest.switch", fallback: "立即切换"),
                    style: .accent,
                    compact: true
                ) {
                    appState.setWorkspaceLens(suggested)
                }
                TroveGlassIconButton(systemImage: "xmark.circle.fill", size: 20, iconSize: 13, isCircular: true) {
                    lensState.suggestedLens = nil
                }
                .help(TroveL10n.t("lens.suggest.dismiss", fallback: "忽略建议"))
                .accessibilityLabel(TroveL10n.t("lens.suggest.dismiss", fallback: "忽略建议"))
            }
            .padding(.horizontal, 12)
            .frame(height: TroveGlassTokens.toolbarPillHeight)
            .frame(maxWidth: maxWidth)
            .troveGlassCapsule(interactive: true)
        }
    }
}

struct CreateVirtualAssetSheet: View {
    @ObservedObject var appState: AppState
    let kind: VirtualPayloadKind

    @ViewState private var nameDraft: String = ""
    @ViewState private var bodyDraft: String = ""
    @ViewState private var tagsDraft: String = ""
    @ViewState private var urlDraft: String = ""
    @ViewState private var swatchHexDraft: String = "#0A84FF, #5E5CE6, #BF5AF2, #FF375F"
    @ViewState private var bezierDraft: String = "0.22, 1.0, 0.36, 1.0"
    @ViewState private var codeLangDraft: String = "swift"

    private var canCreate: Bool {
        switch kind {
        case .palette, .gradient:
            return !parseHexColors().isEmpty
        case .easingCurve:
            return parseBezierPoints().count == 4
        case .webBookmark:
            return !urlDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        default:
            return !bodyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || !nameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    private func parseBezierPoints() -> [Double] {
        bezierDraft
            .split(whereSeparator: { $0 == "," || $0 == " " })
            .compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
    }

    private func parseHexColors() -> [String] {
        let hexChars = CharacterSet(charactersIn: "0123456789abcdefABCDEF")
        return swatchHexDraft
            .components(separatedBy: CharacterSet(charactersIn: ",， \n"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { token in
                guard token.hasPrefix("#") && (token.count == 4 || token.count == 7) else { return false }
                return token.dropFirst().unicodeScalars.allSatisfy { hexChars.contains($0) }
            }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Image(systemName: kind.sfSymbol)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(kind.defaultDomain.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text(TroveL10n.f("virtual.sheet.title", fallback: "新建%@", kind.displayName))
                        .font(.headline)
                    Text(TroveL10n.t("virtual.sheet.subtitle", fallback: "存为库内轻量内联资产，支持 ⌘Z 撤销与开放文件无损导出"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            VStack(alignment: .leading, spacing: 6) {
                Text(TroveL10n.t("virtual.field.name", fallback: "标题"))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                TroveGlassTextField(
                    placeholder: kind.displayName,
                    text: $nameDraft,
                    showsClearButton: true,
                    autoFocusOnAppear: true
                )
            }

            switch kind {
            case .palette, .gradient:
                VStack(alignment: .leading, spacing: 8) {
                    Text(TroveL10n.t("virtual.field.colors", fallback: "色值（逗号分隔 HEX，如 #0A84FF, #FF375F）"))
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    TroveGlassTextField(
                        placeholder: "#0A84FF, #5E5CE6, #FF375F",
                        text: $swatchHexDraft,
                        font: .system(.callout, design: .monospaced),
                        showsClearButton: true
                    )
                    let previewCols = parseHexColors()
                    if !previewCols.isEmpty {
                        if kind == .gradient {
                            let resolvedColors = previewCols.compactMap { TroveFormat.colorFromName($0) }
                            let gradColors = resolvedColors.count >= 2
                                ? resolvedColors
                                : (resolvedColors + resolvedColors)
                            VStack(alignment: .leading, spacing: 5) {
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(
                                        LinearGradient(
                                            colors: gradColors.isEmpty ? [Color.accentColor, Color.purple] : gradColors,
                                            startPoint: .leading,
                                            endPoint: .trailing
                                        )
                                    )
                                    .frame(height: 44)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                                            .strokeBorder(TroveGlassTokens.specularBorder, lineWidth: 0.7)
                                    )
                                HStack(spacing: 6) {
                                    ForEach(Array(previewCols.prefix(6).enumerated()), id: \.offset) { _, hex in
                                        HStack(spacing: 3) {
                                            Circle()
                                                .fill(TroveFormat.colorFromName(hex) ?? Color.gray)
                                                .frame(width: 7, height: 7)
                                            Text(hex.uppercased())
                                                .font(.caption2.monospaced())
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    Spacer(minLength: 0)
                                }
                            }
                        } else {
                            HStack(spacing: 6) {
                                ForEach(Array(previewCols.prefix(8).enumerated()), id: \.offset) { _, hex in
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .fill(TroveFormat.colorFromName(hex) ?? Color.gray)
                                        .frame(height: 32)
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                                .strokeBorder(TroveGlassTokens.specularBorder, lineWidth: 0.5)
                                        )
                                }
                            }
                        }
                    }
                }

            case .easingCurve:
                VStack(alignment: .leading, spacing: 8) {
                    Text(TroveL10n.t("virtual.field.bezier", fallback: "Cubic-Bezier 控制点 (x1, y1, x2, y2)"))
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    TroveGlassTextField(
                        placeholder: "0.22, 1.0, 0.36, 1.0",
                        text: $bezierDraft,
                        font: .system(.callout, design: .monospaced),
                        showsClearButton: true
                    )
                    let pts = parseBezierPoints()
                    if pts.count == 4 {
                        CubicBezierPreviewCanvas(x1: pts[0], y1: pts[1], x2: pts[2], y2: pts[3])
                            .frame(height: 120)
                            .troveRecessedWell(cornerRadius: TroveGlassTokens.controlRadius)
                            .overlay(
                                RoundedRectangle(cornerRadius: TroveGlassTokens.controlRadius, style: .continuous)
                                    .strokeBorder(TroveGlassTokens.specularBorder, lineWidth: 0.6)
                                    .allowsHitTesting(false)
                            )
                    }
                }

            case .webBookmark:
                VStack(alignment: .leading, spacing: 8) {
                    Text(TroveL10n.t("virtual.field.url", fallback: "网址 URL"))
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    TroveGlassTextField(
                        placeholder: "https://example.com",
                        text: $urlDraft,
                        leadingIcon: "link",
                        showsClearButton: true
                    )
                    Text(TroveL10n.t("virtual.field.note", fallback: "摘要备注（可选）"))
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    TextEditor(text: $bodyDraft)
                        .font(.callout)
                        .scrollContentBackground(.hidden)
                        .padding(6)
                        .frame(height: 76)
                        .background(TroveGlassTokens.inputWellFill, in: RoundedRectangle(cornerRadius: TroveGlassTokens.controlRadius, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: TroveGlassTokens.controlRadius, style: .continuous)
                                .strokeBorder(TroveGlassTokens.specularBorder, lineWidth: 0.6)
                                .allowsHitTesting(false)
                        )
                }

            case .codeSnippet:
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Text(TroveL10n.t("virtual.field.language", fallback: "语言"))
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                        TroveGlassTextField(
                            placeholder: "swift / ts / glsl / python",
                            text: $codeLangDraft,
                            font: .caption.monospaced(),
                            showsClearButton: true
                        )
                        .frame(width: 180)
                    }
                    TextEditor(text: $bodyDraft)
                        .font(.system(.callout, design: .monospaced))
                        .scrollContentBackground(.hidden)
                        .padding(6)
                        .frame(height: 150)
                        .background(TroveGlassTokens.inputWellFill, in: RoundedRectangle(cornerRadius: TroveGlassTokens.controlRadius, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: TroveGlassTokens.controlRadius, style: .continuous)
                                .strokeBorder(TroveGlassTokens.specularBorder, lineWidth: 0.6)
                                .allowsHitTesting(false)
                        )
                }

            default:
                VStack(alignment: .leading, spacing: 6) {
                    Text(
                        kind == .promptTemplate
                            ? TroveL10n.t("virtual.field.prompt_hint", fallback: "内容（支持 {{变量名}} 模板占位符）")
                            : TroveL10n.t("virtual.field.content", fallback: "正文内容")
                    )
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    TextEditor(text: $bodyDraft)
                        .font(.callout)
                        .scrollContentBackground(.hidden)
                        .padding(6)
                        .frame(height: 150)
                        .background(TroveGlassTokens.inputWellFill, in: RoundedRectangle(cornerRadius: TroveGlassTokens.controlRadius, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: TroveGlassTokens.controlRadius, style: .continuous)
                                .strokeBorder(TroveGlassTokens.specularBorder, lineWidth: 0.6)
                                .allowsHitTesting(false)
                        )
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text(TroveL10n.t("virtual.field.tags", fallback: "标签（可选，逗号分隔）"))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                TroveGlassTextField(
                    placeholder: "design, inspiration",
                    text: $tagsDraft,
                    leadingIcon: "tag",
                    showsClearButton: true
                )
            }

            if appState.isViewingReadOnlyPhysicalFolder {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "info.circle")
                        .font(.caption)
                        .foregroundStyle(.teal)
                        .padding(.top, 1)
                    Text(TroveL10n.t("virtual.inplace_readonly_note", fallback: "当前位于只读原位磁盘目录，新轻量资产将归入资产域而不写入物理文件夹。"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            HStack {
                Spacer()
                Button(TroveL10n.t("common.cancel", fallback: "取消")) {
                    appState.showCreateVirtualSheetKind = nil
                }
                .keyboardShortcut(.cancelAction)
                Button(TroveL10n.t("common.create", fallback: "创建")) {
                    submitCreation()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!canCreate || !appState.isWritable)
            }
        }
        .padding(20)
        .frame(width: 460)
    }

    private func submitCreation() {
        let tags = TroveFormat.parseTags(tagsDraft)
        var bodyText = bodyDraft
        var bodyJson: [String: Any]? = nil
        var url: String? = nil

        switch kind {
        case .palette, .gradient:
            let colors = parseHexColors()
            bodyText = colors.joined(separator: ", ")
            bodyJson = ["colors": colors]
        case .easingCurve:
            let pts = parseBezierPoints()
            bodyText = String(format: "cubic-bezier(%.2f, %.2f, %.2f, %.2f)", pts[0], pts[1], pts[2], pts[3])
            bodyJson = ["points": pts]
        case .codeSnippet:
            let lang = codeLangDraft.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !lang.isEmpty {
                bodyJson = ["lang": lang]
            }
        case .webBookmark:
            let cleanUrl = urlDraft.trimmingCharacters(in: .whitespacesAndNewlines)
            url = cleanUrl
            if bodyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                bodyText = cleanUrl
            }
            bodyJson = ["url": cleanUrl, "summary": bodyDraft]
        default:
            break
        }

        // Never assign a read-only In-Place physical FS directory ID to a newly created virtual asset.
        if appState.isViewingReadOnlyPhysicalFolder {
            appState.setScope(.domain(kind.defaultDomain))
        }

        appState.createVirtualAsset(
            kind: kind,
            name: nameDraft,
            bodyText: bodyText,
            bodyJson: bodyJson,
            tags: tags,
            url: url
        )
        appState.showCreateVirtualSheetKind = nil
    }
}

private struct CubicBezierPreviewCanvas: View {
    let x1: Double
    let y1: Double
    let x2: Double
    let y2: Double

    var body: some View {
        Canvas { ctx, size in
            let padX: CGFloat = 22
            let padY: CGFloat = 18
            let w = max(1, size.width - padX * 2)
            let h = max(1, size.height - padY * 2)

            let minY = min(0.0, y1, y2)
            let maxY = max(1.0, y1, y2)
            let spanY = max(1.0, maxY - minY)

            func mapPoint(_ x: Double, _ y: Double) -> CGPoint {
                let cx = padX + CGFloat(max(-0.2, min(1.2, x))) * w
                let normY = (y - minY) / spanY
                let cy = padY + CGFloat(1.0 - normY) * h
                return CGPoint(x: cx, y: cy)
            }

            let p0 = mapPoint(0, 0)
            let p1 = mapPoint(x1, y1)
            let p2 = mapPoint(x2, y2)
            let p3 = mapPoint(1, 1)

            // Subtle unit box reference
            let unitRect = CGRect(
                x: p0.x,
                y: p3.y,
                width: max(1, p3.x - p0.x),
                height: max(1, p0.y - p3.y)
            )
            ctx.stroke(
                Path(unitRect),
                with: .color(.secondary.opacity(0.18)),
                style: StrokeStyle(lineWidth: 0.75)
            )

            // Diagonal linear reference line
            var diag = Path()
            diag.move(to: p0)
            diag.addLine(to: p3)
            ctx.stroke(
                diag,
                with: .color(.secondary.opacity(0.28)),
                style: StrokeStyle(lineWidth: 1, dash: [3, 3])
            )

            // Tangent handle lines
            var h1 = Path()
            h1.move(to: p0)
            h1.addLine(to: p1)
            ctx.stroke(h1, with: .color(.orange.opacity(0.55)), lineWidth: 1)

            var h2 = Path()
            h2.move(to: p3)
            h2.addLine(to: p2)
            ctx.stroke(h2, with: .color(.purple.opacity(0.55)), lineWidth: 1)

            // Cubic-bezier curve
            var curve = Path()
            curve.move(to: p0)
            curve.addCurve(to: p3, control1: p1, control2: p2)
            ctx.stroke(
                curve,
                with: .color(.accentColor),
                style: StrokeStyle(lineWidth: 2.2, lineCap: .round)
            )

            // Endpoints & control handles
            for pt in [p0, p3] {
                ctx.fill(
                    Path(ellipseIn: CGRect(x: pt.x - 3, y: pt.y - 3, width: 6, height: 6)),
                    with: .color(.accentColor)
                )
            }
            ctx.fill(
                Path(ellipseIn: CGRect(x: p1.x - 3.5, y: p1.y - 3.5, width: 7, height: 7)),
                with: .color(.orange)
            )
            ctx.fill(
                Path(ellipseIn: CGRect(x: p2.x - 3.5, y: p2.y - 3.5, width: 7, height: 7)),
                with: .color(.purple)
            )
        }
    }
}
