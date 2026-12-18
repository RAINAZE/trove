import AppKit
import CoreGraphics
import Foundation
import SwiftUI

// MARK: - Phase 3 D5 Design Atom & Creative Tools Inspection Stage

struct DesignAtomStageView: View {
    let context: AssetStageContext
    let primaryURL: URL?
    var assetLinks: [AssetLinkRecord] = []
    var isWritable: Bool = true
    var readOnlyReason: String = ""
    var onOpenLinkedAsset: ((String) -> Void)? = nil
    var onSaveVirtualPayload: ((String, [String: Any]) -> Void)? = nil
    var onToast: ((String, ToastSeverity) -> Void)? = nil
    var onCopyText: (String) -> Void

    private enum AtomKind {
        case paletteAndTokens
        case easingCurve
        case brushPack
        case safetensorsModel
        case comfyWorkflow
    }

    @Environment(\.colorScheme) private var colorScheme
    @ViewState private var altCopyFormat: DesignAtomAltCopyFormat = .oklch
    @ViewState private var showWCAGMatrix: Bool = true

    // Easing Playground state
    @ViewState private var useSpringCurve: Bool = false
    @ViewState private var bezierX1: Double = 0.22
    @ViewState private var bezierY1: Double = 1.00
    @ViewState private var bezierX2: Double = 0.36
    @ViewState private var bezierY2: Double = 1.00
    @ViewState private var springResponse: Double = 0.55
    @ViewState private var springDamping: Double = 0.72
    @ViewState private var animDurationSec: Double = 0.90
    @ViewState private var isPlayingEasing: Bool = true
    @ViewState private var easingCycleOrigin: Date = Date()
    @ViewState private var savedEasingSignature: String = ""

    // Async parsed models (zero sync disk I/O in `body`!)
    @ViewState private var parsedSwatches: [DesignAtomSwatch] = []
    @ViewState private var parsedScaleTokens: [DesignAtomScaleToken] = []
    @ViewState private var parsedGradient: DesignGradientSpec? = nil
    @ViewState private var paletteLoadDone: Bool = false
    @ViewState private var aiModelInfo: AIModelHeaderSummary? = nil
    @ViewState private var aiModelLoadDone: Bool = false
    @ViewState private var comfyInfo: ComfyWorkflowSummary? = nil
    @ViewState private var comfyRawJson: String? = nil
    @ViewState private var comfyLoadDone: Bool = false
    @ViewState private var brushPackTitle: String? = nil
    @ViewState private var brushFormatDetail: String = ""
    @ViewState private var brushTotalCount: Int = 0
    @ViewState private var brushPreviews: [(name: String, subtitle: String?, image: NSImage?)] = []
    @ViewState private var brushLoadDone: Bool = false
    @ViewState private var parseTask: Task<Void, Never>? = nil

    private var surfaceFill: Color {
        colorScheme == .dark ? Color(white: 0.11).opacity(0.95) : Color(NSColor.windowBackgroundColor).opacity(0.97)
    }

    private var subCardFill: Color {
        colorScheme == .dark ? Color.white.opacity(0.06) : Color.primary.opacity(0.05)
    }

    private var pillIdleFill: Color {
        colorScheme == .dark ? Color.white.opacity(0.11) : Color.primary.opacity(0.08)
    }

    private var subtleBorder: Color {
        colorScheme == .dark ? Color.white.opacity(0.14) : Color.primary.opacity(0.12)
    }

    private var resolvedKind: AtomKind {
        let ext = AssetTaxonomy.normalizeExt(context.ext)
        if let vk = context.payload?.typedKind {
            switch vk {
            case .palette, .gradient, .designTokens: return .paletteAndTokens
            case .easingCurve: return .easingCurve
            case .comfyWorkflow: return .comfyWorkflow
            default: break
            }
        }
        if context.traits.contains(.easingCurve) { return .easingCurve }
        if context.traits.contains(.workflowGraph) { return .comfyWorkflow }
        if context.traits.contains(.aigcModel) || ["safetensors", "ckpt", "pt", "pth", "gguf", "onnx"].contains(ext) {
            return .safetensorsModel
        }
        if context.traits.contains(.brushPack) || ["abr", "brush", "brushset", "sut"].contains(ext) {
            return .brushPack
        }
        return .paletteAndTokens
    }

    var body: some View {
        ScrollView(.vertical, showsIndicators: true) {
            VStack(alignment: .leading, spacing: 16) {
                stageHeader

                switch resolvedKind {
                case .paletteAndTokens:
                    paletteAndTokensBody
                case .easingCurve:
                    easingPlaygroundBody
                case .brushPack:
                    brushPackBody
                case .safetensorsModel:
                    aiModelBody
                case .comfyWorkflow:
                    comfyWorkflowBody
                }
            }
            .padding(22)
        }
        .frame(maxWidth: 920, maxHeight: 680)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(surfaceFill)
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(subtleBorder, lineWidth: 1)
                )
        )
        .shadow(color: .black.opacity(colorScheme == .dark ? 0.45 : 0.18), radius: 28, y: 12)
        .onAppear { hydrateAtomData() }
        .troveOnChange(of: context.itemId) { _, _ in hydrateAtomData() }
        .onDisappear { parseTask?.cancel() }
    }

    private var stageHeader: some View {
        HStack(spacing: 10) {
            Image(systemName: headerSymbol)
                .font(.title3.weight(.semibold))
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text(context.name.isEmpty ? headerSubtitle : context.name)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(headerSubtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
    }

    private var headerSymbol: String {
        switch resolvedKind {
        case .paletteAndTokens: return "paintpalette"
        case .easingCurve: return "point.topleft.down.to.point.bottomright.curvepath"
        case .brushPack: return "paintbrush.pointed"
        case .safetensorsModel: return "cpu"
        case .comfyWorkflow: return "point.3.connected.trianglepath.dotted"
        }
    }

    private var headerSubtitle: String {
        switch resolvedKind {
        case .paletteAndTokens:
            return TroveL10n.f("stage.atom.subtitle.palette", fallback: "色板 / 渐变 / Design Tokens · 点按复制 HEX · ⌥ 点按复制 %@", altCopyFormat.rawValue)
        case .easingCurve:
            return TroveL10n.t("stage.atom.subtitle.easing", fallback: "缓动曲线 120Hz 动效试玩台 · Cubic-Bezier & Spring")
        case .brushPack:
            return TroveL10n.t("stage.atom.subtitle.brush", fallback: "笔刷库预览网")
        case .safetensorsModel:
            return TroveL10n.t("stage.atom.subtitle.aimodel", fallback: "AI 模型权重元数据卡（零权重加载）")
        case .comfyWorkflow:
            return TroveL10n.t("stage.atom.subtitle.comfy", fallback: "ComfyUI 工作流节点拓扑摘要")
        }
    }

    // MARK: - 1. Palette / Gradient / Design Tokens + WCAG Contrast Matrix

    private var paletteAndTokensBody: some View {
        let items = parsedSwatches
        let scaleItems = parsedScaleTokens
        let isGradientAsset = context.payload?.typedKind == .gradient
        return VStack(alignment: .leading, spacing: 14) {
            if !paletteLoadDone {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(TroveL10n.t("stage.atom.palette.loading", fallback: "正在解析色板与设计令牌…"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(subCardFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            } else if items.isEmpty && scaleItems.isEmpty && parsedGradient == nil {
                VStack(alignment: .leading, spacing: 6) {
                    Label(
                        TroveL10n.t("stage.atom.palette.empty_title", fallback: "未从该文件提取到色板或令牌条目"),
                        systemImage: "exclamationmark.triangle"
                    )
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.orange)
                    Text(
                        TroveL10n.t(
                            "stage.atom.palette.empty_hint",
                            fallback: "支持 Adobe .ase / .aco、macOS .clr、Procreate .swatches、GIMP .gpl 及 Design Tokens JSON / CSS（含 HEX / RGB / HSL / OKLCH / 间距 / 字号 / 圆角）。"
                        )
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(subCardFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            } else {
                // Dedicated Real Gradient Preview Card (with exact angle & stop positions)
                if let grad = parsedGradient, (isGradientAsset || items.count >= 2) {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            switch grad.kind {
                            case .linear(let deg):
                                metaPill("Linear · \(Int(deg.rounded()))°", tint: .secondary)
                            case .radial:
                                metaPill("Radial", tint: .secondary)
                            }
                            metaPill(TroveL10n.f("stage.atom.gradient.stops", fallback: "%d 色标", grad.stops.count), tint: .secondary)
                            Spacer()
                            Button(TroveL10n.t("stage.atom.gradient.copy_css", fallback: "复制 CSS 渐变")) {
                                onCopyText("background: \(grad.cssString);")
                            }
                            .buttonStyle(.plain)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(TroveGlassTokens.accentPillFill, in: Capsule())
                        }

                        let gStops = grad.stops.map {
                            Gradient.Stop(color: Color(red: $0.rgb.r, green: $0.rgb.g, blue: $0.rgb.b), location: $0.location)
                        }
                        Group {
                            switch grad.kind {
                            case .linear:
                                let pts = grad.swiftUIStartEnd
                                LinearGradient(stops: gStops, startPoint: pts.start, endPoint: pts.end)
                            case .radial:
                                RadialGradient(stops: gStops, center: .center, startRadius: 4, endRadius: 220)
                            }
                        }
                        .frame(height: isGradientAsset ? 120 : 42)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(subtleBorder, lineWidth: 0.8)
                        )

                        if isGradientAsset {
                            Text(grad.cssString)
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                                .lineLimit(2)
                        }
                    }
                    .padding(isGradientAsset ? 12 : 0)
                    .background(isGradientAsset ? subCardFill : Color.clear, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }

                if !items.isEmpty {
                    // Alt-copy format picker + Batch CSS / SwiftUI export
                    HStack(spacing: 8) {
                        Text(TroveL10n.t("stage.atom.palette.alt_format", fallback: "⌥ 点按格式"))
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)

                        ForEach(DesignAtomAltCopyFormat.allCases) { fmt in
                            let active = altCopyFormat == fmt
                            Button(fmt.rawValue) {
                                altCopyFormat = fmt
                            }
                            .buttonStyle(.plain)
                            .font(.caption2.weight(active ? .semibold : .regular))
                            .foregroundStyle(active ? Color.white : Color.primary.opacity(0.8))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(active ? Color.accentColor : pillIdleFill, in: Capsule())
                        }

                        Spacer()

                        metaPill(TroveL10n.f("stage.atom.palette.count", fallback: "%d 色", items.count), tint: .secondary)

                        Button(TroveL10n.t("stage.atom.palette.copy_css", fallback: "复制 CSS 变量")) {
                            let css = items.enumerated().map { idx, sw in
                                "  \(DesignAtomColorMath.formatCSSVariable(index: idx, hex: sw.hex, tokenName: sw.name))"
                            }.joined(separator: "\n")
                            onCopyText(":root {\n\(css)\n}")
                        }
                        .buttonStyle(.plain)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(pillIdleFill, in: Capsule())

                        Button(TroveL10n.t("stage.atom.palette.copy_swiftui", fallback: "复制 SwiftUI")) {
                            let code = items.enumerated().map { idx, sw in
                                "static let swatch\(idx + 1) = \(DesignAtomColorMath.formatSwiftUIColor(sw.rgb))"
                            }.joined(separator: "\n")
                            onCopyText(code)
                        }
                        .buttonStyle(.plain)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(Color.accentColor, in: Capsule())
                    }

                    // Large Interactive Swatch Grid
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 120), spacing: 10)], spacing: 10) {
                        ForEach(Array(items.enumerated()), id: \.element.id) { idx, sw in
                            let color = Color(red: sw.rgb.r, green: sw.rgb.g, blue: sw.rgb.b)
                            let oklch = DesignAtomColorMath.formatOKLCH(sw.rgb)
                            Button {
                                let isOption = NSEvent.modifierFlags.contains(.option)
                                if isOption {
                                    switch altCopyFormat {
                                    case .oklch: onCopyText(oklch)
                                    case .swiftUI: onCopyText(DesignAtomColorMath.formatSwiftUIColor(sw.rgb))
                                    case .cssVar: onCopyText(DesignAtomColorMath.formatCSSVariable(index: idx, hex: sw.hex, tokenName: sw.name))
                                    }
                                } else {
                                    onCopyText(sw.hex)
                                }
                            } label: {
                                VStack(alignment: .leading, spacing: 5) {
                                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .fill(color)
                                        .frame(height: 86)
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                                .strokeBorder(subtleBorder, lineWidth: 0.8)
                                        )
                                    if let swName = sw.name, !swName.isEmpty {
                                        Text(swName)
                                            .font(.caption2.weight(.medium))
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                    }
                                    Text(sw.hex)
                                        .font(.system(.caption, design: .monospaced).weight(.semibold))
                                        .foregroundStyle(.primary)
                                    Text(oklch)
                                        .font(.system(size: 9.5, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                .padding(8)
                                .background(subCardFill, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                            }
                            .buttonStyle(.plain)
                            .help(TroveL10n.f("stage.atom.palette.swatch_help", fallback: "点按复制 %@ · 按住 ⌥ 点按复制 %@", sw.hex, altCopyFormat.rawValue))
                        }
                    }

                    // WCAG AA / AAA Contrast Matrix
                    let matrixItems = Array(items.prefix(6))
                    if !matrixItems.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text(TroveL10n.t("stage.atom.wcag.title", fallback: "WCAG 2.1 对比度矩阵（AA ≥ 4.5 · AAA ≥ 7.0）"))
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.primary)
                                Spacer()
                                Button(showWCAGMatrix
                                    ? TroveL10n.t("stage.atom.wcag.collapse", fallback: "收起")
                                    : TroveL10n.t("stage.atom.wcag.expand", fallback: "展开")) {
                                    showWCAGMatrix.toggle()
                                }
                                .buttonStyle(.plain)
                                .font(.caption2)
                                .foregroundStyle(Color.accentColor)
                            }

                            if showWCAGMatrix {
                                let whiteRGB = DesignAtomColorMath.RGB(r: 1, g: 1, b: 1)
                                let blackRGB = DesignAtomColorMath.RGB(r: 0, g: 0, b: 0)
                                VStack(spacing: 4) {
                                    ForEach(Array(matrixItems.enumerated()), id: \.element.id) { _, sw in
                                        let rWhite = DesignAtomColorMath.contrastRatio(sw.rgb, whiteRGB)
                                        let rBlack = DesignAtomColorMath.contrastRatio(sw.rgb, blackRGB)
                                        HStack(spacing: 8) {
                                            RoundedRectangle(cornerRadius: 4)
                                                .fill(Color(red: sw.rgb.r, green: sw.rgb.g, blue: sw.rgb.b))
                                                .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(subtleBorder, lineWidth: 0.5))
                                                .frame(width: 22, height: 18)
                                            Text(sw.hex)
                                                .font(.system(.caption2, design: .monospaced).weight(.semibold))
                                                .foregroundStyle(.primary)
                                                .frame(minWidth: 64, alignment: .leading)

                                            wcagBadge(label: TroveL10n.t("stage.atom.wcag.vs_white", fallback: "vs 白"), ratio: rWhite)
                                            wcagBadge(label: TroveL10n.t("stage.atom.wcag.vs_black", fallback: "vs 黑"), ratio: rBlack)

                                            if let first = matrixItems.first, first.hex != sw.hex {
                                                let rPair = DesignAtomColorMath.contrastRatio(sw.rgb, first.rgb)
                                                wcagBadge(label: "vs #1", ratio: rPair)
                                            }
                                            Spacer()
                                        }
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 5)
                                        .background(subCardFill, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                                    }
                                }
                            }
                        }
                        .padding(12)
                        .background(subCardFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                }

                // Non-color Design Tokens (Spacing, Font-Size, Border-Radius, Shadow)
                if !scaleItems.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text(TroveL10n.f("stage.atom.tokens.scale_title", fallback: "尺寸 / 字号 / 圆角令牌 (%d)", scaleItems.count))
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.primary)
                            Spacer()
                        }
                        VStack(spacing: 5) {
                            ForEach(scaleItems) { tok in
                                Button {
                                    onCopyText(tok.value)
                                } label: {
                                    HStack(spacing: 10) {
                                        metaPill(tok.category.rawValue, tint: .secondary)
                                        Text(tok.name)
                                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                        Spacer()
                                        scaleTokenVisualPreview(tok)
                                        Text(tok.value)
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                            .frame(minWidth: 56, alignment: .trailing)
                                    }
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 5)
                                    .background(subCardFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                }
                                .buttonStyle(.plain)
                                .help(TroveL10n.f("stage.atom.tokens.copy_help", fallback: "点按复制 %@", tok.value))
                            }
                        }
                    }
                    .padding(12)
                    .background(subCardFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
            }
        }
    }

    private func scaleTokenTint(_ cat: DesignAtomScaleToken.Category) -> Color {
        switch cat {
        case .spacing: return .cyan
        case .fontSize: return .mint
        case .radius: return .purple
        case .shadow: return .orange
        }
    }

    @ViewBuilder
    private func scaleTokenVisualPreview(_ tok: DesignAtomScaleToken) -> some View {
        switch tok.category {
        case .spacing:
            let barW = max(6, min(96, CGFloat(tok.numericPx ?? 16)))
            RoundedRectangle(cornerRadius: 2, style: .continuous)
                .fill(Color.cyan.opacity(0.65))
                .frame(width: barW, height: 8)
        case .radius:
            let r = max(0, min(11, CGFloat(tok.numericPx ?? 6)))
            RoundedRectangle(cornerRadius: r, style: .continuous)
                .strokeBorder(Color.purple, lineWidth: 1.5)
                .frame(width: 22, height: 22)
        case .fontSize:
            let sz = max(9, min(20, CGFloat(tok.numericPx ?? 13)))
            Text("Aa")
                .font(.system(size: sz, weight: .semibold))
                .foregroundStyle(.mint)
        case .shadow:
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .fill(Color.orange.opacity(0.35))
                .frame(width: 20, height: 14)
                .shadow(color: .black.opacity(0.4), radius: 3, y: 2)
        }
    }

    @ViewBuilder
    private func wcagBadge(label: String, ratio: Double) -> some View {
        let grade = DesignAtomColorMath.wcagGrade(ratio: ratio)
        let tint: Color = grade == "AAA" ? .green : (grade == "AA" ? .mint : (grade == "AA+" ? .orange : .red))
        HStack(spacing: 4) {
            Text(label)
                .foregroundStyle(.secondary)
            Text(String(format: "%.1f:1", ratio))
                .foregroundStyle(.primary)
            Text(grade)
                .fontWeight(.bold)
                .foregroundStyle(tint)
        }
        .font(.system(size: 10, design: .monospaced))
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(tint.opacity(0.14), in: Capsule())
    }

    // MARK: - 2. 120Hz Easing Curve Playground (Cubic-Bezier & Spring)

    private var currentEasingSignature: String {
        String(
            format: "%d|%.3f|%.3f|%.3f|%.3f|%.3f|%.3f|%.3f",
            useSpringCurve ? 1 : 0,
            bezierX1, bezierY1, bezierX2, bezierY2,
            springResponse, springDamping, animDurationSec
        )
    }

    private var isEasingDirty: Bool {
        !savedEasingSignature.isEmpty && savedEasingSignature != currentEasingSignature
    }

    private func saveEasingToVirtualAsset() {
        guard let onSaveVirtualPayload else { return }
        guard isWritable else {
            onToast?(readOnlyReason, .warning)
            return
        }
        let payloadDict: [String: Any] = [
            "kind": useSpringCurve ? "spring" : "cubic-bezier",
            "points": [bezierX1, bezierY1, bezierX2, bezierY2],
            "x1": bezierX1,
            "y1": bezierY1,
            "x2": bezierX2,
            "y2": bezierY2,
            "response": springResponse,
            "damping": springDamping,
            "duration": animDurationSec,
            "css": easingCSSString,
            "swiftui": easingSwiftUIString,
        ]
        onSaveVirtualPayload(easingCSSString, payloadDict)
        savedEasingSignature = currentEasingSignature
        onToast?(TroveL10n.t("stage.atom.easing.saved", fallback: "缓动曲线已保存到资产"), .success)
    }

    private var easingPlaygroundBody: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Button("Cubic-Bezier") { useSpringCurve = false }
                    .buttonStyle(.plain)
                    .font(.caption.weight(!useSpringCurve ? .semibold : .regular))
                    .foregroundStyle(!useSpringCurve ? Color.white : Color.primary.opacity(0.8))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(!useSpringCurve ? Color.accentColor : pillIdleFill, in: Capsule())

                Button(TroveL10n.t("stage.atom.easing.spring", fallback: "Spring 弹簧")) { useSpringCurve = true }
                    .buttonStyle(.plain)
                    .font(.caption.weight(useSpringCurve ? .semibold : .regular))
                    .foregroundStyle(useSpringCurve ? Color.white : Color.primary.opacity(0.8))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(useSpringCurve ? Color.accentColor : pillIdleFill, in: Capsule())

                Spacer()

                if onSaveVirtualPayload != nil {
                    Button {
                        saveEasingToVirtualAsset()
                    } label: {
                        HStack(spacing: 5) {
                            if isEasingDirty {
                                Circle()
                                    .fill(Color.orange)
                                    .frame(width: 6, height: 6)
                            }
                            Image(systemName: "square.and.arrow.down")
                                .font(.caption2.weight(.semibold))
                            Text(TroveL10n.t("stage.atom.easing.save", fallback: "保存曲线"))
                                .font(.caption.weight(.semibold))
                        }
                        .foregroundStyle(isEasingDirty && isWritable ? .white : .primary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(
                            isEasingDirty && isWritable ? Color.green.opacity(0.82) : pillIdleFill,
                            in: Capsule()
                        )
                    }
                    .buttonStyle(.plain)
                    .disabled(!isWritable || !isEasingDirty)
                    .opacity(isWritable ? (isEasingDirty ? 1.0 : 0.55) : 0.4)
                    .help(isWritable
                        ? TroveL10n.t("stage.atom.easing.save_help", fallback: "将当前缓动曲线参数写回内联资产")
                        : readOnlyReason)
                }

                Button {
                    isPlayingEasing.toggle()
                    easingCycleOrigin = Date()
                } label: {
                    Label(
                        isPlayingEasing
                            ? TroveL10n.t("stage.atom.easing.pause", fallback: "暂停")
                            : TroveL10n.t("stage.atom.easing.play", fallback: "播放"),
                        systemImage: isPlayingEasing ? "pause.fill" : "play.fill"
                    )
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(pillIdleFill, in: Capsule())
                }
                .buttonStyle(.plain)

                Button(TroveL10n.t("stage.atom.easing.copy_css", fallback: "复制 CSS")) {
                    onCopyText(easingCSSString)
                }
                .buttonStyle(.plain)
                .font(.caption.weight(.medium))
                .foregroundStyle(.primary)
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(pillIdleFill, in: Capsule())

                Button(TroveL10n.t("stage.atom.palette.copy_swiftui", fallback: "复制 SwiftUI")) {
                    onCopyText(easingSwiftUIString)
                }
                .buttonStyle(.plain)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Color.accentColor, in: Capsule())
            }

            // 120Hz Live Motion Ball + Curve Graph
            TimelineView(.animation(minimumInterval: 1.0 / 120.0, paused: !isPlayingEasing)) { tl in
                let cycle = animDurationSec + 0.45
                let elapsed = tl.date.timeIntervalSince(easingCycleOrigin).truncatingRemainder(dividingBy: cycle)
                let normT = max(0, min(1, elapsed / max(0.1, animDurationSec)))
                let easedVal: Double = useSpringCurve
                    ? EasingEvalMath.evalSpring(t: elapsed, response: springResponse, dampingFraction: springDamping)
                    : EasingEvalMath.evalCubicBezier(t: normT, x1: bezierX1, y1: bezierY1, x2: bezierX2, y2: bezierY2)

                VStack(spacing: 12) {
                    // Curve Plot
                    GeometryReader { geo in
                        let w = max(1, geo.size.width)
                        let h = max(1, geo.size.height)
                        let pad: CGFloat = 24
                        let plotW = w - pad * 2
                        let plotH = h - pad * 2

                        Canvas { ctx, _ in
                            ctx.stroke(
                                Path(CGRect(x: pad, y: pad, width: plotW, height: plotH)),
                                with: .color(subtleBorder),
                                lineWidth: 1
                            )
                            var curvePath = Path()
                            let steps = 96
                            for i in 0...steps {
                                let frac = Double(i) / Double(steps)
                                let yNorm = useSpringCurve
                                    ? EasingEvalMath.evalSpring(t: frac * animDurationSec, response: springResponse, dampingFraction: springDamping)
                                    : EasingEvalMath.evalCubicBezier(t: frac, x1: bezierX1, y1: bezierY1, x2: bezierX2, y2: bezierY2)
                                let pt = CGPoint(x: pad + CGFloat(frac) * plotW, y: (h - pad) - CGFloat(yNorm) * plotH)
                                if i == 0 { curvePath.move(to: pt) } else { curvePath.addLine(to: pt) }
                            }
                            ctx.stroke(curvePath, with: .color(Color.accentColor), style: StrokeStyle(lineWidth: 3, lineCap: .round))

                            let dotX = pad + CGFloat(normT) * plotW
                            let dotY = (h - pad) - CGFloat(easedVal) * plotH
                            ctx.fill(Path(ellipseIn: CGRect(x: dotX - 5.5, y: dotY - 5.5, width: 11, height: 11)), with: .color(.orange))
                        }
                    }
                    .frame(height: 190)
                    .background(
                        colorScheme == .dark ? Color.black.opacity(0.32) : Color.primary.opacity(0.04),
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                    )

                    // 120Hz Animated Motion Ball Track
                    GeometryReader { geo in
                        let trackW = max(1, geo.size.width - 48)
                        let x = 24 + CGFloat(easedVal) * trackW
                        ZStack(alignment: .leading) {
                            Capsule()
                                .fill(subtleBorder)
                                .frame(height: 6)
                                .padding(.horizontal, 24)
                            Circle()
                                .fill(
                                    RadialGradient(
                                        colors: [Color.orange, Color.accentColor],
                                        center: .topLeading,
                                        startRadius: 2,
                                        endRadius: 20
                                    )
                                )
                                .frame(width: 28, height: 28)
                                .shadow(color: Color.accentColor.opacity(0.55), radius: 8)
                                .position(x: x, y: geo.size.height * 0.5)
                        }
                    }
                    .frame(height: 44)
                    .background(subCardFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
            }

            // Parameter Sliders
            if useSpringCurve {
                HStack(spacing: 14) {
                    labeledSlider("Response", value: $springResponse, range: 0.15...1.40, fmt: "%.2fs")
                    labeledSlider("Damping", value: $springDamping, range: 0.20...1.20, fmt: "%.2f")
                    labeledSlider(TroveL10n.t("stage.atom.easing.duration", fallback: "周期"), value: $animDurationSec, range: 0.30...1.80, fmt: "%.2fs")
                }
            } else {
                VStack(spacing: 8) {
                    HStack(spacing: 14) {
                        labeledSlider("x1", value: $bezierX1, range: 0...1, fmt: "%.2f")
                        labeledSlider("y1", value: $bezierY1, range: -0.5...1.5, fmt: "%.2f")
                    }
                    HStack(spacing: 14) {
                        labeledSlider("x2", value: $bezierX2, range: 0...1, fmt: "%.2f")
                        labeledSlider("y2", value: $bezierY2, range: -0.5...1.5, fmt: "%.2f")
                    }
                }
            }

            Text("\(easingCSSString)   |   \(easingSwiftUIString)")
                .font(.system(.caption2, design: .monospaced))
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
        }
    }

    private var easingCSSString: String {
        if useSpringCurve {
            return String(format: "/* spring(response: %.2fs, damping: %.2f) */", springResponse, springDamping)
        }
        return String(format: "cubic-bezier(%.2f, %.2f, %.2f, %.2f)", bezierX1, bezierY1, bezierX2, bezierY2)
    }

    private var easingSwiftUIString: String {
        if useSpringCurve {
            return String(format: ".spring(response: %.2f, dampingFraction: %.2f)", springResponse, springDamping)
        }
        return String(format: ".timingCurve(%.2f, %.2f, %.2f, %.2f, duration: %.2f)", bezierX1, bezierY1, bezierX2, bezierY2, animDurationSec)
    }

    @ViewBuilder
    private func labeledSlider(_ label: String, value: Binding<Double>, range: ClosedRange<Double>, fmt: String) -> some View {
        HStack(spacing: 6) {
            Text(label)
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
                .frame(minWidth: 58, alignment: .leading)
            Slider(value: value, in: range)
                .controlSize(.mini)
            Text(String(format: fmt, value.wrappedValue))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.primary)
                .frame(minWidth: 42, alignment: .trailing)
        }
    }

    // MARK: - 3. Brush Pack Preview Grid (.abr / .brush / .brushset / .sut)

    private var brushPackBody: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                metaPill(brushFormatDetail.isEmpty ? context.ext.uppercased() : brushFormatDetail, tint: .secondary)
                metaPill(
                    TroveL10n.f("stage.atom.brush.count", fallback: "%d 笔刷", max(brushTotalCount, max(brushPreviews.count, context.members.count))),
                    tint: .secondary
                )
                if let title = brushPackTitle, !title.isEmpty {
                    metaPill(title, tint: .secondary)
                }
                Spacer()
            }

            if !brushLoadDone {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(TroveL10n.t("stage.atom.brush.loading", fallback: "正在解析笔刷采样与缩略图…"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(subCardFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            } else if !brushPreviews.isEmpty {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 128), spacing: 10)], spacing: 10) {
                    ForEach(Array(brushPreviews.enumerated()), id: \.offset) { _, entry in
                        VStack(spacing: 6) {
                            ZStack {
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(Color.black.opacity(colorScheme == .dark ? 0.35 : 0.78))
                                if let img = entry.image {
                                    Image(nsImage: img)
                                        .resizable()
                                        .aspectRatio(contentMode: .fit)
                                        .padding(6)
                                } else {
                                    Image(systemName: "scribble.variable")
                                        .font(.title2)
                                        .foregroundStyle(.white.opacity(0.55))
                                }
                            }
                            .frame(height: 84)

                            Text(entry.name)
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.primary)
                                .lineLimit(1)

                            if let sub = entry.subtitle, !sub.isEmpty {
                                Text(sub)
                                    .font(.system(size: 9.5, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        .frame(maxWidth: .infinity)
                        .padding(8)
                        .background(subCardFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                }
            } else {
                Text(
                    TroveL10n.t(
                        "stage.atom.brush.empty",
                        fallback: "未能从此笔刷文件中提取内置笔尖图像（可能为纯参数笔刷或受加密保护）。"
                    )
                )
                .font(.callout)
                .foregroundStyle(.secondary)
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(subCardFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
        }
    }

    // MARK: - 4. AI Model Card (.safetensors / .gguf / .onnx / .ckpt)

    private var aiModelBody: some View {
        let arch = aiModelInfo?.architecture ?? context.domainMeta?.aigcArch ?? context.ext.uppercased()
        return VStack(alignment: .leading, spacing: 14) {
            if !aiModelLoadDone {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(TroveL10n.t("stage.atom.aimodel.loading", fallback: "正在读取模型头元数据（零权重加载）…"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(subCardFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            } else {
                FlowLayout(spacing: 6, lineSpacing: 6) {
                    metaPill(arch, tint: .secondary)
                    if let info = aiModelInfo {
                        metaPill(info.precisionSummary, tint: .secondary)
                        if let tc = info.tensorCount {
                            metaPill("\(tc) Tensors", tint: .secondary)
                        }
                        if let bytes = info.fileSizeBytes, bytes > 0 {
                            metaPill(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file), tint: .secondary)
                        }
                    }
                    metaPill(aiModelInfo?.formatBadge ?? context.ext.uppercased(), tint: .secondary)
                }

                if let notice = aiModelInfo?.safetyNotice, !notice.isEmpty {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "shield.lefthalf.filled")
                            .foregroundStyle(.orange)
                        Text(notice)
                            .font(.caption)
                            .foregroundStyle(.primary)
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }

                if let triggers = aiModelInfo?.triggerWords, !triggers.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(TroveL10n.t("stage.atom.aimodel.triggers", fallback: "触发词 / Trigger Words"))
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.primary)
                            Spacer()
                            Button(TroveL10n.t("stage.atom.aimodel.copy_triggers", fallback: "复制全部触发词")) {
                                onCopyText(triggers.joined(separator: ", "))
                            }
                            .buttonStyle(.plain)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(Color.accentColor)
                        }
                        FlowLayout(spacing: 6, lineSpacing: 6) {
                            ForEach(triggers, id: \.self) { tw in
                                Button(tw) {
                                    onCopyText(tw)
                                }
                                .buttonStyle(.plain)
                                .font(.caption.monospaced())
                                .foregroundStyle(.primary)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(Color.accentColor.opacity(0.20), in: Capsule())
                            }
                        }
                    }
                    .padding(12)
                    .background(subCardFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }

                if let pairs = aiModelInfo?.metadataPairs, !pairs.isEmpty {
                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(pairs, id: \.key) { pair in
                            HStack {
                                Text(pair.key)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Text(pair.value)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.primary)
                                    .textSelection(.enabled)
                                    .lineLimit(1)
                            }
                        }
                    }
                    .padding(12)
                    .background(subCardFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                } else if aiModelInfo == nil {
                    Text(TroveL10n.t("stage.atom.aimodel.unreadable", fallback: "无法解析该模型文件头信息。"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(subCardFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }

                if !assetLinks.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(TroveL10n.f("stage.atom.aimodel.links", fallback: "关联样例图 / asset_links (%d)", assetLinks.count))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.primary)
                        FlowLayout(spacing: 6, lineSpacing: 6) {
                            ForEach(assetLinks) { link in
                                let targetId = link.srcAssetId == context.itemId ? link.dstAssetId : link.srcAssetId
                                Button {
                                    onOpenLinkedAsset?(targetId)
                                } label: {
                                    Label("\(link.linkKind) · \(targetId.prefix(10))", systemImage: "link")
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(Color.accentColor)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 4)
                                        .background(Color.accentColor.opacity(0.14), in: Capsule())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .padding(12)
                    .background(subCardFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
            }
        }
    }

    // MARK: - 5. ComfyUI Node Topology Summary Card

    private var comfyWorkflowBody: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let wf = comfyInfo {
                FlowLayout(spacing: 6, lineSpacing: 6) {
                    metaPill(TroveL10n.f("stage.atom.comfy.nodes", fallback: "%d 节点", wf.nodeCount), tint: .secondary)
                    metaPill(TroveL10n.f("stage.atom.comfy.links", fallback: "%d 连线", wf.linkCount), tint: .secondary)
                    if let samp = wf.samplerSummary {
                        metaPill(samp, tint: .secondary)
                    }
                }

                if !wf.checkpoints.isEmpty || !wf.loras.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        if !wf.checkpoints.isEmpty {
                            Text("Checkpoint: \(wf.checkpoints.joined(separator: ", "))")
                                .font(.caption.monospaced())
                                .foregroundStyle(.primary)
                                .textSelection(.enabled)
                        }
                        if !wf.loras.isEmpty {
                            Text("LoRA: \(wf.loras.joined(separator: ", "))")
                                .font(.caption.monospaced())
                                .foregroundStyle(.orange)
                                .textSelection(.enabled)
                        }
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(subCardFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }

                if !wf.positivePrompts.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Label(TroveL10n.t("stage.atom.comfy.positive_prompt", fallback: "正向提示词 (Positive Prompt)"), systemImage: "sparkles")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.mint)
                            Spacer()
                            Button {
                                onCopyText(wf.positivePrompts.joined(separator: "\n\n"))
                            } label: {
                                Label(TroveL10n.t("common.copy", fallback: "复制"), systemImage: "doc.on.doc")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                        ForEach(Array(wf.positivePrompts.enumerated()), id: \.offset) { _, p in
                            Text(p)
                                .font(.caption)
                                .foregroundStyle(.primary.opacity(0.92))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(9)
                                .background(Color.mint.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }
                    }
                    .padding(12)
                    .background(subCardFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }

                if !wf.negativePrompts.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Label(TroveL10n.t("stage.atom.comfy.negative_prompt", fallback: "反向提示词 (Negative Prompt)"), systemImage: "minus.circle")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.orange)
                            Spacer()
                            Button {
                                onCopyText(wf.negativePrompts.joined(separator: "\n\n"))
                            } label: {
                                Label(TroveL10n.t("common.copy", fallback: "复制"), systemImage: "doc.on.doc")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                        ForEach(Array(wf.negativePrompts.enumerated()), id: \.offset) { _, p in
                            Text(p)
                                .font(.caption)
                                .foregroundStyle(.primary.opacity(0.85))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(9)
                                .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }
                    }
                    .padding(12)
                    .background(subCardFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text(TroveL10n.t("stage.atom.comfy.topology", fallback: "节点拓扑分布"))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                    FlowLayout(spacing: 6, lineSpacing: 6) {
                        ForEach(wf.topNodeTypes, id: \.type) { entry in
                            HStack(spacing: 4) {
                                Text(entry.type)
                                    .foregroundStyle(.primary)
                                Text("×\(entry.count)")
                                    .foregroundStyle(Color.accentColor)
                                    .fontWeight(.bold)
                            }
                            .font(.caption2.monospaced())
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(pillIdleFill, in: Capsule())
                        }
                    }
                }
                .padding(12)
                .background(subCardFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            } else if !comfyLoadDone {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(TroveL10n.t("stage.atom.comfy.loading", fallback: "正在解析 ComfyUI 工作流 JSON 节点拓扑…"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    Label(
                        TroveL10n.t("stage.atom.comfy.parse_failed", fallback: "未能识别标准 ComfyUI 节点图结构"),
                        systemImage: "exclamationmark.triangle"
                    )
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.orange)
                    Text(TroveL10n.t("stage.atom.comfy.parse_failed_hint", fallback: "该 JSON 未包含 ComfyUI `nodes` 数组或 API `class_type` 节点映射。"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(subCardFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }

            if let json = comfyRawJson ?? context.payload?.bodyJson ?? context.payload?.bodyText, !json.isEmpty {
                Button(TroveL10n.t("stage.atom.comfy.copy_json", fallback: "复制工作流 JSON")) {
                    onCopyText(json)
                }
                .buttonStyle(.plain)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color.accentColor, in: Capsule())
            }
        }
    }

    @ViewBuilder
    private func metaPill(_ text: String, tint: Color) -> some View {
        Text(text)
            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
            .foregroundStyle(tint)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(tint.opacity(0.16), in: Capsule())
    }

    // MARK: - Async Hydration (Zero Main-Thread File I/O)

    private func hydrateAtomData() {
        parseTask?.cancel()
        parsedSwatches = []
        parsedScaleTokens = []
        parsedGradient = nil
        paletteLoadDone = false
        aiModelInfo = nil
        aiModelLoadDone = false
        comfyInfo = nil
        comfyRawJson = nil
        comfyLoadDone = false
        brushPackTitle = nil
        brushFormatDetail = ""
        brushTotalCount = 0
        brushPreviews = []
        brushLoadDone = false

        useSpringCurve = false
        if let pts = context.payload?.easingControlPoints, pts.count == 4 {
            bezierX1 = Double(pts[0])
            bezierY1 = Double(pts[1])
            bezierX2 = Double(pts[2])
            bezierY2 = Double(pts[3])
        }
        if let rawJson = context.payload?.bodyJson,
           let data = rawJson.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        {
            if let k = obj["kind"] as? String, k.lowercased() == "spring" {
                useSpringCurve = true
            }
            if let r = (obj["response"] as? NSNumber)?.doubleValue { springResponse = max(0.15, min(1.4, r)) }
            if let d = (obj["damping"] as? NSNumber)?.doubleValue { springDamping = max(0.20, min(1.2, d)) }
            if let dur = (obj["duration"] as? NSNumber)?.doubleValue { animDurationSec = max(0.30, min(1.8, dur)) }
            if let x1 = (obj["x1"] as? NSNumber)?.doubleValue,
               let y1 = (obj["y1"] as? NSNumber)?.doubleValue,
               let x2 = (obj["x2"] as? NSNumber)?.doubleValue,
               let y2 = (obj["y2"] as? NSNumber)?.doubleValue
            {
                bezierX1 = x1; bezierY1 = y1; bezierX2 = x2; bezierY2 = y2
            }
        }
        savedEasingSignature = currentEasingSignature

        let kind = resolvedKind
        let ext = AssetTaxonomy.normalizeExt(context.ext)
        let url = primaryURL
        let archHint = context.domainMeta?.aigcArch
        let payloadSwatches = context.payload?.swatchHexColors ?? []
        let payloadJson = context.payload?.bodyJson
        let payloadText = context.payload?.bodyText
        let members = context.members

        parseTask = Task.detached(priority: .userInitiated) {
            switch kind {
            case .paletteAndTokens:
                let parsed = DesignPaletteParser.parse(
                    url: url,
                    ext: ext,
                    payloadSwatches: payloadSwatches,
                    payloadJson: payloadJson,
                    payloadText: payloadText
                )
                let scaleTokens = DesignPaletteParser.parseScaleTokens(
                    url: url,
                    payloadJson: payloadJson,
                    payloadText: payloadText
                )
                let gradSpec = DesignGradientParser.parse(
                    payloadJson: payloadJson,
                    payloadText: payloadText,
                    swatches: parsed
                )
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    self.parsedSwatches = parsed
                    self.parsedScaleTokens = scaleTokens
                    self.parsedGradient = gradSpec
                    self.paletteLoadDone = true
                }

            case .safetensorsModel:
                let summary: AIModelHeaderSummary? = url.flatMap {
                    AIModelHeaderSummary.inspect(url: $0, ext: ext, fallbackArch: archHint)
                }
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    self.aiModelInfo = summary
                    self.aiModelLoadDone = true
                }

            case .comfyWorkflow:
                let raw: String? = {
                    if let payloadJson, !payloadJson.isEmpty { return payloadJson }
                    if let payloadText, !payloadText.isEmpty { return payloadText }
                    if let url, !ICloudPlatformService.isDataless(path: url.path) {
                        if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
                           let sz = attrs[.size] as? NSNumber,
                           sz.int64Value > 0, sz.int64Value <= 16 * 1024 * 1024
                        {
                            return try? String(contentsOf: url, encoding: .utf8)
                        }
                    }
                    return nil
                }()
                let summary = raw.flatMap(ComfyWorkflowSummary.parse(jsonString:))
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    self.comfyRawJson = raw
                    self.comfyInfo = summary
                    self.comfyLoadDone = true
                }

            case .brushPack:
                let pack = DesignBrushParser.parse(url: url, ext: ext, members: members)
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    self.brushPackTitle = pack.packTitle
                    self.brushFormatDetail = pack.formatDetail
                    self.brushTotalCount = pack.totalBrushCount
                    self.brushPreviews = pack.stamps.map { st in
                        let img = st.cgImage.map { NSImage(cgImage: $0, size: NSSize(width: $0.width, height: $0.height)) }
                        return (st.name, st.subtitle, img)
                    }
                    self.brushLoadDone = true
                }

            case .easingCurve:
                break
            }
        }
    }
}
