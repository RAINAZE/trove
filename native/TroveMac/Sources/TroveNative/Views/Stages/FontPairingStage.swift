import AppKit
import AVFoundation
import Combine
import CoreText
import Foundation
import Metal
import QuartzCore
import SceneKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - 4. Dual-Font Heading / Body Pairing Workbench

struct DualFontPairingStageView: View {
    enum TypographicScalePreset: String, CaseIterable, Identifiable {
        case minorThird = "1.25×"
        case augmentedFourth = "1.414×"
        case goldenRatio = "1.618×"

        var id: String { rawValue }
        var ratio: Double {
            switch self {
            case .minorThird: return 1.25
            case .augmentedFourth: return 1.414
            case .goldenRatio: return 1.618
            }
        }
    }

    let headingURL: URL
    let headingTitle: String
    let bodyURL: URL
    let bodyTitle: String
    let onSwapFonts: (() -> Void)?
    let onToast: (String, ToastSeverity) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @ViewState private var headingFaces: [FontFaceDescriptorInfo] = []
    @ViewState private var bodyFaces: [FontFaceDescriptorInfo] = []
    @ViewState private var selectedHeadingFaceId: Int = 0
    @ViewState private var selectedBodyFaceId: Int = 0
    @ViewState private var headingVariations: [Int: Double] = [:]
    @ViewState private var bodyVariations: [Int: Double] = [:]

    @ViewState private var headingSize: Double = 36.0
    @ViewState private var bodySize: Double = 16.0
    @ViewState private var bodyLineHeight: Double = 1.60
    @ViewState private var headingTracking: Double = -0.4
    @ViewState private var bodyTracking: Double = 0.0
    @ViewState private var isLightPaper: Bool = true
    @ViewState private var headingSample: String = TroveL10n.t(
        "font.pairing.default_heading",
        fallback: "字体的秩序与呼吸 · Designing Typographic Hierarchy"
    )
    @ViewState private var bodySample: String = TroveL10n.t(
        "font.pairing.default_body",
        fallback: "优秀的标题与正文配对，在对比与统一之间建立清晰的信息节奏。Good typography pairs expressive display contrast with calm, effortless body legibility across Chinese and Latin scripts — 0123456789."
    )
    @ViewState private var isLoading: Bool = true

    private var activeHeadingFace: FontFaceDescriptorInfo? {
        headingFaces.first(where: { $0.id == selectedHeadingFaceId }) ?? headingFaces.first
    }

    private var activeBodyFace: FontFaceDescriptorInfo? {
        bodyFaces.first(where: { $0.id == selectedBodyFaceId }) ?? bodyFaces.first
    }

    var body: some View {
        VStack(spacing: 10) {
            // Controls Bar
            HStack(spacing: 10) {
                // Heading face picker
                HStack(spacing: 6) {
                    Text(TroveL10n.t("font.pairing.heading_tag", fallback: "标题 H1"))
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Color.accentColor, in: Capsule())

                    if headingFaces.count > 1 {
                        Picker("", selection: $selectedHeadingFaceId) {
                            ForEach(headingFaces) { face in
                                Text("\(face.familyName) \(face.styleName)").tag(face.id)
                            }
                        }
                        .pickerStyle(.menu)
                        .frame(maxWidth: 180)
                    } else {
                        Text(activeHeadingFace?.displayName ?? headingTitle)
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                    }
                }

                if let onSwapFonts {
                    Button {
                        onSwapFonts()
                    } label: {
                        Image(systemName: "arrow.left.arrow.right")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help(TroveL10n.t("font.pairing.swap_help", fallback: "交换标题与正文字体"))
                    .accessibilityLabel(TroveL10n.t("font.pairing.swap_help", fallback: "交换标题与正文字体"))
                }

                // Body face picker
                HStack(spacing: 6) {
                    Text(TroveL10n.t("font.pairing.body_tag", fallback: "正文 Body"))
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Color.mint, in: Capsule())

                    if bodyFaces.count > 1 {
                        Picker("", selection: $selectedBodyFaceId) {
                            ForEach(bodyFaces) { face in
                                Text("\(face.familyName) \(face.styleName)").tag(face.id)
                            }
                        }
                        .pickerStyle(.menu)
                        .frame(maxWidth: 180)
                    } else {
                        Text(activeBodyFace?.displayName ?? bodyTitle)
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 6)

                // Scale Ratio Presets
                HStack(spacing: 4) {
                    ForEach(TypographicScalePreset.allCases) { preset in
                        Button(preset.rawValue) {
                            headingSize = min(76, max(20, (bodySize * preset.ratio * 1.4).rounded()))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                }

                Button {
                    isLightPaper.toggle()
                } label: {
                    Image(systemName: isLightPaper ? "moon.fill" : "sun.max.fill")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help(TroveL10n.t("font.stage.toggle_canvas", fallback: "切换深浅纸面"))
                .accessibilityLabel(TroveL10n.t("font.stage.toggle_canvas", fallback: "切换深浅纸面"))

                Button {
                    copyPairingCSS()
                } label: {
                    Label(TroveL10n.t("font.pairing.copy_css", fallback: "复制配对 CSS"), systemImage: "chevron.left.forwardslash.chevron.right")
                        .font(.caption2.weight(.semibold))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .troveDarkStageGlassCard(cornerRadius: 12, interactive: false)

            // Size / LineHeight / Tracking / Variable Axes Controls
            VStack(spacing: 8) {
                HStack(spacing: 14) {
                    HStack(spacing: 5) {
                        Text(TroveL10n.f("font.pairing.h_size", fallback: "标题 %.0fpt", headingSize))
                            .font(.caption2.monospacedDigit())
                            .frame(minWidth: 66, alignment: .leading)
                        Slider(value: $headingSize, in: 20...76, step: 1)
                            .controlSize(.mini)
                            .frame(width: 96)
                    }
                    HStack(spacing: 5) {
                        Text(TroveL10n.f("font.pairing.b_size", fallback: "正文 %.0fpt", bodySize))
                            .font(.caption2.monospacedDigit())
                            .frame(minWidth: 66, alignment: .leading)
                        Slider(value: $bodySize, in: 11...26, step: 0.5)
                            .controlSize(.mini)
                            .frame(width: 86)
                    }
                    HStack(spacing: 5) {
                        Text(TroveL10n.f("font.pairing.line_height", fallback: "行距 %.2f", bodyLineHeight))
                            .font(.caption2.monospacedDigit())
                            .frame(minWidth: 62, alignment: .leading)
                        Slider(value: $bodyLineHeight, in: 1.15...2.2, step: 0.05)
                            .controlSize(.mini)
                            .frame(width: 82)
                    }
                    HStack(spacing: 5) {
                        Text(TroveL10n.f("font.pairing.tracking", fallback: "字距 %+.1f", bodyTracking))
                            .font(.caption2.monospacedDigit())
                            .frame(minWidth: 64, alignment: .leading)
                        Slider(value: $bodyTracking, in: -1.5...4.0, step: 0.1)
                            .controlSize(.mini)
                            .frame(width: 72)
                    }
                    Spacer()
                }

                // Per-font variable axes (if either font is a Variable Font)
                if let hFace = activeHeadingFace, !hFace.variationAxes.isEmpty {
                    variableAxisRow(
                        label: "H1",
                        tint: Color.accentColor,
                        axes: hFace.variationAxes,
                        values: $headingVariations
                    )
                }
                if let bFace = activeBodyFace, !bFace.variationAxes.isEmpty {
                    variableAxisRow(
                        label: "Body",
                        tint: Color.mint,
                        axes: bFace.variationAxes,
                        values: $bodyVariations
                    )
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .troveDarkStageGlassCard(cornerRadius: 12, interactive: false)

            // Live Editorial Pairing Specimen Canvas
            let bgColor: Color = isLightPaper
                ? Color(red: 0.975, green: 0.97, blue: 0.955)
                : Color(red: 0.095, green: 0.10, blue: 0.115)
            let primaryInk: Color = isLightPaper ? Color(white: 0.10) : Color(white: 0.95)
            let secondaryInk: Color = isLightPaper ? Color(white: 0.36) : Color(white: 0.68)

            Group {
                if isLoading {
                    ProgressView(TroveL10n.t("font.stage.loading", fallback: "正在解析字体家族与 OpenType 字形…"))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 18) {
                            // Editable inline specimen bar
                            HStack(spacing: 8) {
                                TextField(TroveL10n.t("font.pairing.edit_heading", fallback: "标题试排文本…"), text: $headingSample)
                                    .textFieldStyle(.roundedBorder)
                                    .font(.caption)
                                TextField(TroveL10n.t("font.pairing.edit_body", fallback: "正文试排文本…"), text: $bodySample)
                                    .textFieldStyle(.roundedBorder)
                                    .font(.caption)
                            }

                            VStack(alignment: .leading, spacing: 14) {
                                // Eyebrow kicker
                                Text(
                                    "\(activeHeadingFace?.familyName ?? headingTitle)  ×  \(activeBodyFace?.familyName ?? bodyTitle)  ·  \(String(format: "%.0f / %.0f pt (%.2f×)", headingSize, bodySize, headingSize / max(1, bodySize)))"
                                )
                                .font(.caption2.monospaced().weight(.semibold))
                                .foregroundStyle(secondaryInk)

                                // Display Heading (H1)
                                if let hFace = activeHeadingFace {
                                    let hFont = LightboxFontInspector.makeNSFont(
                                        from: hFace.descriptor,
                                        size: CGFloat(headingSize),
                                        variations: headingVariations,
                                        enabledFeatures: ["liga"]
                                    )
                                    Text(headingSample)
                                        .font(Font(hFont))
                                        .tracking(headingTracking)
                                        .foregroundStyle(primaryInk)
                                        .fixedSize(horizontal: false, vertical: true)

                                    // Subhead (H2 at 62% of H1)
                                    let h2Font = LightboxFontInspector.makeNSFont(
                                        from: hFace.descriptor,
                                        size: CGFloat(max(16, headingSize * 0.60)),
                                        variations: headingVariations,
                                        enabledFeatures: ["liga"]
                                    )
                                    Text(TroveL10n.t("font.pairing.subhead_sample", fallback: "01. 视觉层级与字重节奏 — Scale, Contrast & Rhythm"))
                                        .font(Font(h2Font))
                                        .foregroundStyle(primaryInk.opacity(0.86))
                                        .fixedSize(horizontal: false, vertical: true)
                                }

                                Divider()
                                    .overlay(primaryInk.opacity(0.14))

                                // Body Paragraph
                                if let bFace = activeBodyFace {
                                    let bFont = LightboxFontInspector.makeNSFont(
                                        from: bFace.descriptor,
                                        size: CGFloat(bodySize),
                                        variations: bodyVariations,
                                        enabledFeatures: ["liga"]
                                    )
                                    let lineSpacing = max(0, CGFloat(bodySize * (bodyLineHeight - 1.0)))
                                    Text(bodySample)
                                        .font(Font(bFont))
                                        .tracking(bodyTracking)
                                        .lineSpacing(lineSpacing)
                                        .foregroundStyle(primaryInk.opacity(0.92))
                                        .fixedSize(horizontal: false, vertical: true)

                                    // Caption / Numeric specimen in Body font
                                    let capFont = LightboxFontInspector.makeNSFont(
                                        from: bFace.descriptor,
                                        size: CGFloat(max(11, bodySize * 0.82)),
                                        variations: bodyVariations,
                                        enabledFeatures: ["liga", "tnum"]
                                    )
                                    Text("FIG. 01 — 2026-12-06 · 1440×900 · Display P3 · 0123456789 · AaBbCcDdEeFfGg")
                                        .font(Font(capFont))
                                        .tracking(bodyTracking + 0.3)
                                        .foregroundStyle(secondaryInk)
                                }
                            }
                            .padding(28)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(bgColor, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .strokeBorder(primaryInk.opacity(0.10), lineWidth: 0.75)
                            )
                        }
                        .padding(8)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onAppear {
            isLightPaper = (colorScheme == .light)
        }
        .task(id: "\(headingURL.path)|\(bodyURL.path)") {
            await loadBothFontFiles()
        }
    }

    private func variableAxisRow(
        label: String,
        tint: Color,
        axes: [FontVariationAxisInfo],
        values: Binding<[Int: Double]>
    ) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                Text(label)
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(tint)
                ForEach(axes) { axis in
                    HStack(spacing: 5) {
                        Text("\(axis.name) (\(axis.tag))")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Slider(
                            value: Binding(
                                get: { values.wrappedValue[axis.id] ?? axis.defaultValue },
                                set: { values.wrappedValue[axis.id] = $0 }
                            ),
                            in: axis.minValue...axis.maxValue
                        )
                        .controlSize(.mini)
                        .frame(width: 84)
                        Text(String(format: "%.0f", values.wrappedValue[axis.id] ?? axis.defaultValue))
                            .font(.caption2.monospacedDigit())
                            .frame(width: 32, alignment: .trailing)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.primary.opacity(0.05), in: Capsule())
                }
            }
        }
    }

    private func loadBothFontFiles() async {
        isLoading = true
        let hURL = headingURL
        let bURL = bodyURL
        let result: ([FontFaceDescriptorInfo], [FontFaceDescriptorInfo]) = await Task.detached(priority: .userInitiated) {
            let hf = LightboxFontInspector.inspectIncludingWOFF2(url: hURL)?.faces ?? []
            let bf = LightboxFontInspector.inspectIncludingWOFF2(url: bURL)?.faces ?? []
            return (hf, bf)
        }.value
        guard !Task.isCancelled else { return }
        headingFaces = result.0
        bodyFaces = result.1
        selectedHeadingFaceId = result.0.first?.id ?? 0
        selectedBodyFaceId = result.1.first?.id ?? 0
        headingVariations = Dictionary(uniqueKeysWithValues: (result.0.first?.variationAxes ?? []).map { ($0.id, $0.defaultValue) })
        bodyVariations = Dictionary(uniqueKeysWithValues: (result.1.first?.variationAxes ?? []).map { ($0.id, $0.defaultValue) })
        isLoading = false
    }

    private func copyPairingCSS() {
        let hName = activeHeadingFace?.familyName ?? headingTitle
        let bName = activeBodyFace?.familyName ?? bodyTitle
        let css = """
        :root {
          --font-heading: "\(hName)", sans-serif;
          --font-body: "\(bName)", sans-serif;
          --size-h1: \(Int(headingSize.rounded()))px;
          --size-body: \(String(format: "%.1f", bodySize))px;
          --line-height-body: \(String(format: "%.2f", bodyLineHeight));
          --tracking-body: \(String(format: "%.2f", bodyTracking))px;
        }
        h1 { font-family: var(--font-heading); font-size: var(--size-h1); letter-spacing: \(String(format: "%.2f", headingTracking))px; }
        body { font-family: var(--font-body); font-size: var(--size-body); line-height: var(--line-height-body); letter-spacing: var(--tracking-body); }
        """
        TrovePasteboard.copy(
            css,
            onToast: onToast,
            toastMessage: TroveL10n.t("font.pairing.toast.copied_css", fallback: "已复制双字体配对 CSS 到剪贴板")
        )
    }
}
