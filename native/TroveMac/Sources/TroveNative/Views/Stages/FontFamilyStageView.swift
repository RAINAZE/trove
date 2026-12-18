import AppKit
import Combine
import CoreText
import Foundation
import QuickLookUI
import SwiftUI

/// Resolved font face entry for the Phase 1 D6 Font Family Inspection Stage (single font or multi-member font family).
struct FontFamilyMatrixEntry: Identifiable, @unchecked Sendable {
    let id: String
    let url: URL
    let weightValue: Int
    let isItalic: Bool
    let face: FontFaceDescriptorInfo
}

private enum FontSpecimenMode: String, CaseIterable, Identifiable {
    case waterfall
    case paragraph
    case glyphGrid
    case pairing

    var id: String { rawValue }

    var label: String {
        switch self {
        case .waterfall:
            return TroveL10n.t("font.stage.mode.waterfall", fallback: "瀑布试字")
        case .paragraph:
            return TroveL10n.t("font.stage.mode.paragraph", fallback: "段落排版")
        case .glyphGrid:
            return TroveL10n.t("font.stage.mode.glyphs", fallback: "字形表")
        case .pairing:
            return TroveL10n.t("font.stage.mode.pairing", fallback: "配对试排")
        }
    }

    var systemImage: String {
        switch self {
        case .waterfall: return "textformat.size"
        case .paragraph: return "text.alignleft"
        case .glyphGrid: return "square.grid.3x3"
        case .pairing: return "textformat.alt"
        }
    }
}

private enum FontGlyphFilterCategory: String, CaseIterable, Identifiable {
    case all
    case latin
    case symbols
    case cjk

    var id: String { rawValue }

    var label: String {
        switch self {
        case .all: return TroveL10n.t("font.stage.glyph_cat.all", fallback: "全部")
        case .latin: return TroveL10n.t("font.stage.glyph_cat.latin", fallback: "拉丁字母")
        case .symbols: return TroveL10n.t("font.stage.glyph_cat.symbols", fallback: "数字与符号")
        case .cjk: return TroveL10n.t("font.stage.glyph_cat.cjk", fallback: "中日韩汉字")
        }
    }

    func matches(_ scalar: UInt32) -> Bool {
        switch self {
        case .all:
            return true
        case .latin:
            return (0x0041...0x005A).contains(scalar)
                || (0x0061...0x007A).contains(scalar)
                || (0x00C0...0x024F).contains(scalar)
                || (0x1E00...0x1EFF).contains(scalar)
        case .symbols:
            return (0x0021...0x0040).contains(scalar)
                || (0x005B...0x0060).contains(scalar)
                || (0x007B...0x007E).contains(scalar)
                || (0x00A1...0x00BF).contains(scalar)
                || (0x2000...0x2BFF).contains(scalar)
                || (0x3000...0x303F).contains(scalar)
                || (0xFF01...0xFF60).contains(scalar)
        case .cjk:
            return (0x4E00...0x9FFF).contains(scalar)
                || (0x3400...0x4DBF).contains(scalar)
                || (0x3040...0x30FF).contains(scalar)
                || (0xAC00...0xD7AF).contains(scalar)
                || (0xF900...0xFAFF).contains(scalar)
                || (0x20000...0x2CEAF).contains(scalar)
        }
    }
}

/// Phase 1 D6 Font Family Inspection Stage:
/// - Weight × Italic matrix across all font family compound members (or multi-face TTC/OTC)
/// - 3-mode specimen switcher: Waterfall | Paragraph Typography | Unicode Glyph Grid
/// - Reuses `LightboxFontInspector` `fvar` variable-axis sliders (+ Reset) & full OpenType feature switches
/// - Displays CJK coverage (`SC/TC/JP/KR`), commercial license badges, and System-Installed vs Session-Active state
/// - One-click zero-copy macOS session activation via `FontActivationService.shared` + variable/family CSS `@font-face` export
struct FontFamilyStageView: View {
    let context: AssetStageContext
    let primaryURL: URL
    let onOpenQuickLook: () -> Void
    let onOpenDefaultApp: () -> Void
    let onToast: (String, ToastSeverity) -> Void
    var fontLensState: FontLensState? = nil
    var libHandle: TroveLibraryHandle? = nil
    var vaultFilter: StageVaultFilter = .none

    private struct LibraryFontCandidate: Identifiable, Equatable, Sendable {
        let id: String
        let title: String
        let path: String
    }

    @ObservedObject private var activationService = FontActivationService.shared
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let waterfallSizes: [CGFloat] = [14, 20, 32, 48, 64]

    @ViewState private var entries: [FontFamilyMatrixEntry] = []
    @ViewState private var selectedEntryId: String = ""
    @ViewState private var specimenMode: FontSpecimenMode = .waterfall
    @ViewState private var sampleText: String = TroveL10n.t(
        "font.tryout.default_sample",
        fallback: "永和九年，岁在癸丑 · The quick brown fox jumps over the lazy dog 0123456789"
    )
    @ViewState private var paragraphSize: Double = 16.0
    @ViewState private var paragraphTracking: Double = 0.0
    @ViewState private var paragraphLineHeight: Double = 1.55
    @ViewState private var isLightCanvas: Bool = false
    @ViewState private var hasUserToggledCanvas: Bool = false
    @ViewState private var isLoading: Bool = true
    @ViewState private var variationValues: [Int: Double] = [:]
    @ViewState private var enabledFeatures: Set<String> = ["liga"]
    @ViewState private var glyphScalars: [UInt32] = []
    @ViewState private var glyphLoadedEntryId: String = ""
    @ViewState private var isLoadingGlyphs: Bool = false
    @ViewState private var glyphCategory: FontGlyphFilterCategory = .all
    @ViewState private var glyphSearch: String = ""
    @ViewState private var loadTask: Task<Void, Never>? = nil
    @ViewState private var glyphTask: Task<Void, Never>? = nil
    @ViewState private var pairedBodyFontURL: URL? = nil
    @ViewState private var pairedBodyFontTitle: String = ""
    @ViewState private var swapPairingRoles: Bool = false
    @ViewState private var libraryFontCandidates: [LibraryFontCandidate] = []
    @ViewState private var isLoadingLibraryFonts: Bool = false

    private var activeEntry: FontFamilyMatrixEntry? {
        entries.first(where: { $0.id == selectedEntryId }) ?? entries.first
    }

    private var activatableFamilyURLs: [URL] {
        var urls: [URL] = []
        var seen = Set<String>()
        for m in context.members {
            if let p = m.resolvedPath, !p.isEmpty, seen.insert(p).inserted {
                urls.append(URL(fileURLWithPath: p))
            }
        }
        if seen.insert(primaryURL.path).inserted {
            urls.insert(primaryURL, at: 0)
        }
        return urls
    }

    private var canActivateAnyFile: Bool {
        activatableFamilyURLs.contains { FontActivationService.isActivatableExtension($0.pathExtension) }
    }

    private var activationState: FontActivationState {
        activationService.activationState(assetId: context.itemId, fontURLs: activatableFamilyURLs)
    }

    private var cjkBadges: [String] {
        let mask = context.domainMeta?.fontCjkMask ?? 0
        var out: [String] = []
        if (mask & (1 << 0)) != 0 { out.append("SC") }
        if (mask & (1 << 1)) != 0 { out.append("TC") }
        if (mask & (1 << 2)) != 0 { out.append("JP") }
        if (mask & (1 << 3)) != 0 { out.append("KR") }
        if out.isEmpty && context.traits.contains(.fontCjk) {
            out.append("CJK")
        }
        return out
    }

    private var filteredGlyphScalars: [UInt32] {
        let trimmed = glyphSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        if glyphCategory == .all && trimmed.isEmpty {
            return glyphScalars
        }
        let upper = trimmed.uppercased()
        let hexTarget: UInt32? = {
            if upper.hasPrefix("U+"), let v = UInt32(upper.dropFirst(2), radix: 16) {
                return v
            }
            if upper.hasPrefix("0X"), let v = UInt32(upper.dropFirst(2), radix: 16) {
                return v
            }
            if upper.count >= 2 && upper.count <= 6, let v = UInt32(upper, radix: 16) {
                return v
            }
            return nil
        }()
        let queryScalars = Set(trimmed.unicodeScalars.map(\.value))
        return glyphScalars.filter { cp in
            guard glyphCategory.matches(cp) else { return false }
            if trimmed.isEmpty { return true }
            if let hexTarget, cp == hexTarget { return true }
            if queryScalars.contains(cp) { return true }
            let hex = String(format: "%04X", cp)
            return hex.contains(upper.replacingOccurrences(of: "U+", with: ""))
        }
    }

    var body: some View {
        Group {
            if isLoading {
                ProgressView(TroveL10n.t("font.stage.loading", fallback: "正在解析字体家族与 OpenType 字形…"))
                    .controlSize(.large)
                    .foregroundStyle(.primary)
            } else if let current = activeEntry {
                loadedStageBody(current: current)
            } else {
                // Honest inline fallback card + QuickLook preview (never double-runs LightboxFontInspector)
                inlineFallbackCard
            }
        }
        .onAppear {
            if !hasUserToggledCanvas { isLightCanvas = (colorScheme == .light) }
            if let lensText = fontLensState?.liveText, !lensText.isEmpty {
                sampleText = lensText
            }
            loadFamilyFaces()
        }
        .onReceive(
            (fontLensState?.$liveText.eraseToAnyPublisher())
                ?? Empty<String, Never>().eraseToAnyPublisher()
        ) { nextLive in
            if !nextLive.isEmpty,
               nextLive != sampleText,
               fontLensState?.draftText == nextLive
            {
                sampleText = nextLive
            }
        }
        .troveOnChange(of: sampleText) { _, nextText in
            if let lens = fontLensState, !nextText.isEmpty, lens.draftText != nextText {
                lens.draftText = nextText
            }
        }
        .troveOnChange(of: colorScheme) { _, next in
            if !hasUserToggledCanvas { isLightCanvas = (next == .light) }
        }
        .troveOnChange(of: primaryURL) { _, _ in loadFamilyFaces() }
        .troveOnChange(of: context.itemId) { _, _ in loadFamilyFaces() }
        .troveOnChange(of: specimenMode) { _, next in
            if next == .glyphGrid, let current = activeEntry {
                loadGlyphTableIfNeeded(for: current)
            } else if next == .pairing {
                loadLibraryFontsIfNeeded()
            }
        }
        .troveOnChange(of: selectedEntryId) { _, _ in
            if specimenMode == .glyphGrid, let current = activeEntry {
                loadGlyphTableIfNeeded(for: current)
            }
        }
        .troveOnChange(of: vaultFilter) { _, _ in
            libraryFontCandidates = []
            if specimenMode == .pairing {
                loadLibraryFontsIfNeeded()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .troveLightboxEscapePressed)) { note in
            guard let box = note.object as? LightboxEscapeConsumeBox, !box.consumed else { return }
            if !glyphSearch.isEmpty {
                glyphSearch = ""
                box.consumed = true
            } else if glyphCategory != .all {
                glyphCategory = .all
                box.consumed = true
            }
        }
        .onDisappear {
            loadTask?.cancel()
            glyphTask?.cancel()
        }
    }

    // MARK: - Loaded Font Family Stage

    private func loadedStageBody(current: FontFamilyMatrixEntry) -> some View {
        let face = current.face
        let fgColor: Color = isLightCanvas ? Color(white: 0.10) : Color(white: 0.96)
        let subFgColor: Color = isLightCanvas ? Color(white: 0.42) : Color(white: 0.62)
        let canvasBg: Color = isLightCanvas
            ? Color(red: 0.97, green: 0.965, blue: 0.95)
            : Color(red: 0.09, green: 0.095, blue: 0.11)
        let dividerColor: Color = isLightCanvas ? Color.black.opacity(0.09) : Color.white.opacity(0.10)

        return VStack(spacing: 12) {
            loadedHeaderSection(current: current, face: face)
            if entries.count > 1 {
                weightItalicMatrixBar
            }
            if !face.variationAxes.isEmpty {
                loadedVariableAxesSection(face: face)
            }
            loadedModeAndFeatureSection
            loadedSpecimenCanvasSection(
                current: current,
                fgColor: fgColor,
                subFgColor: subFgColor,
                canvasBg: canvasBg,
                dividerColor: dividerColor
            )
        }
        .padding(18)
        .frame(maxWidth: 960, maxHeight: .infinity)
    }

    private func loadedHeaderSection(current: FontFamilyMatrixEntry, face: FontFaceDescriptorInfo) -> some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    Text(context.domainMeta?.fontFamily ?? face.familyName)
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    Text(face.styleName)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(TroveGlassTokens.darkStageSurfaceFill, in: Capsule())

                    if entries.count > 1 {
                        Text(TroveL10n.f("font.stage.styles_count", fallback: "%d 字重", entries.count))
                            .font(.caption2.monospacedDigit().weight(.semibold))
                            .foregroundStyle(.cyan)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.cyan.opacity(0.16), in: Capsule())
                    }

                    if !face.variationAxes.isEmpty || context.traits.contains(.variableFont) {
                        Text(TroveL10n.t("font.badge.variable", fallback: "可变字体"))
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.purple)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.purple.opacity(0.22), in: Capsule())
                    }
                }

                HStack(spacing: 6) {
                    Text(
                        TroveL10n.f(
                            "font.stage.glyphs_upm_meta",
                            fallback: "%d 字形 · UPM %u",
                            face.glyphCount,
                            face.unitsPerEm
                        )
                    )
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)

                    ForEach(cjkBadges, id: \.self) { tag in
                        Text(tag)
                            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(.mint)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.mint.opacity(0.16), in: Capsule())
                    }

                    if let lic = context.domainMeta?.fontLicense, !lic.isEmpty {
                        Text(lic)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(context.traits.contains(.fontCommercialOk) ? .green : .orange)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(
                                (context.traits.contains(.fontCommercialOk) ? Color.green : Color.orange).opacity(0.16),
                                in: Capsule()
                            )
                    } else if context.traits.contains(.fontCommercialOk) {
                        Text(TroveL10n.t("font.badge.commercial_ok", fallback: "可商用"))
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.green)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(Color.green.opacity(0.16), in: Capsule())
                    }
                }
            }

            Spacer(minLength: 8)

            // System-Installed vs Zero-Copy Session Activation control
            if canActivateAnyFile && !context.itemId.isEmpty {
                switch activationState {
                case .systemInstalled:
                    Label(
                        TroveL10n.t("font.badge.system_installed", fallback: "系统已安装"),
                        systemImage: "checkmark.seal.fill"
                    )
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.green)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5.5)
                    .background(Color.green.opacity(0.16), in: Capsule())
                    .overlay(Capsule().strokeBorder(Color.green.opacity(0.35), lineWidth: 0.6))
                    .help(TroveL10n.t("font.badge.system_installed_tooltip", fallback: "该字体已安装于 macOS 系统或字体册，无需临时激活"))

                case .sessionActive, .inactive:
                    let isActive = (activationState == .sessionActive)
                    Button {
                        toggleActivation()
                    } label: {
                        Label(
                            isActive
                                ? TroveL10n.t("font.action.deactivate_session", fallback: "停用字体")
                                : TroveL10n.t("font.action.activate_session", fallback: "临时激活字体"),
                            systemImage: isActive ? "checkmark.circle.fill" : "bolt.circle"
                        )
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .background(
                            isActive ? Color.green.opacity(0.85) : Color.accentColor,
                            in: Capsule()
                        )
                        .foregroundStyle(.white)
                    }
                    .buttonStyle(.plain)
                    .help(TroveL10n.t("font.action.activate_tooltip", fallback: "免安装临时激活至 macOS 当前会话，退出 Trove 自动释放"))
                }
            }

            // CSS @font-face Copy (single face or full family menu)
            if entries.count > 1 {
                Menu {
                    Button {
                        copyCSSFontFace(entries: [current])
                    } label: {
                        Label(
                            TroveL10n.t("font.action.copy_css_single", fallback: "复制当前字重 @font-face"),
                            systemImage: "doc.on.doc"
                        )
                    }
                    Button {
                        copyCSSFontFace(entries: entries)
                    } label: {
                        Label(
                            TroveL10n.f("font.action.copy_css_family", fallback: "复制完整字族 @font-face（%d 个字重）", entries.count),
                            systemImage: "doc.on.doc.fill"
                        )
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.left.forwardslash.chevron.right")
                            .font(.caption2.weight(.semibold))
                        Text(TroveL10n.t("font.action.copy_css_fontface", fallback: "复制 @font-face"))
                            .font(.caption.weight(.medium))
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5.5)
                    .background(TroveGlassTokens.darkStageSurfaceFill, in: Capsule())
                    .overlay(Capsule().strokeBorder(TroveGlassTokens.darkStageBorder, lineWidth: 0.5))
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
            } else {
                Button {
                    copyCSSFontFace(entries: [current])
                } label: {
                    Label(
                        TroveL10n.t("font.action.copy_css_fontface", fallback: "复制 @font-face"),
                        systemImage: "chevron.left.forwardslash.chevron.right"
                    )
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5.5)
                    .background(TroveGlassTokens.darkStageSurfaceFill, in: Capsule())
                    .overlay(Capsule().strokeBorder(TroveGlassTokens.darkStageBorder, lineWidth: 0.5))
                }
                .buttonStyle(.plain)
            }

            Button {
                hasUserToggledCanvas = true
                isLightCanvas.toggle()
            } label: {
                Image(systemName: isLightCanvas ? "moon.fill" : "sun.max.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 28, height: 28)
                    .background(TroveGlassTokens.darkStageSurfaceFill, in: Circle())
                    .overlay(Circle().strokeBorder(TroveGlassTokens.darkStageBorder, lineWidth: 0.5))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(TroveL10n.t("font.stage.toggle_canvas", fallback: "切换深浅纸面"))
            .help(TroveL10n.t("font.stage.toggle_canvas", fallback: "切换深浅纸面"))
        }
    }

    private func loadedVariableAxesSection(face: FontFaceDescriptorInfo) -> some View {
        let isAxesModified = face.variationAxes.contains { axis in
            abs((variationValues[axis.id] ?? axis.defaultValue) - axis.defaultValue) > 0.05
        }
        return HStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(face.variationAxes) { axis in
                        HStack(spacing: 6) {
                            Text("\(axis.name) (\(axis.tag))")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Slider(
                                value: Binding(
                                    get: { variationValues[axis.id] ?? axis.defaultValue },
                                    set: { variationValues[axis.id] = $0 }
                                ),
                                in: axis.minValue...axis.maxValue
                            )
                            .controlSize(.mini)
                            .frame(width: 92)
                            Text(String(format: "%.0f", variationValues[axis.id] ?? axis.defaultValue))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .frame(width: 34, alignment: .trailing)
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(TroveGlassTokens.darkStageSurfaceFill, in: Capsule())
                    }
                }
            }

            Button {
                resetVariations(for: face)
            } label: {
                Label(
                    TroveL10n.t("font.stage.reset_axes", fallback: "重置默认"),
                    systemImage: "arrow.counterclockwise"
                )
                .font(.caption2.weight(.medium))
                .foregroundStyle(isAxesModified ? Color.accentColor : Color.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(TroveGlassTokens.darkStageSurfaceFill, in: Capsule())
                .overlay(Capsule().strokeBorder(TroveGlassTokens.darkStageBorder, lineWidth: 0.5))
            }
            .buttonStyle(.plain)
            .disabled(!isAxesModified)
            .fixedSize()
        }
    }

    private var loadedModeAndFeatureSection: some View {
        VStack(spacing: 12) {
            HStack(spacing: 10) {
                HStack(spacing: 3) {
                    ForEach(FontSpecimenMode.allCases) { mode in
                        let isSelected = (specimenMode == mode)
                        Button {
                            specimenMode = mode
                        } label: {
                            Label(mode.label, systemImage: mode.systemImage)
                                .font(.caption2.weight(isSelected ? .semibold : .medium))
                                .foregroundStyle(isSelected ? Color.white : Color.primary.opacity(0.85))
                                .padding(.horizontal, 9)
                                .padding(.vertical, 5)
                                .background(
                                    isSelected ? Color.accentColor : Color.clear,
                                    in: Capsule()
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(2)
                .background(TroveGlassTokens.darkStageSurfaceFill, in: Capsule())
                .overlay(Capsule().strokeBorder(TroveGlassTokens.darkStageBorder, lineWidth: 0.5))
                .fixedSize()

                if specimenMode != .glyphGrid {
                    TextField(TroveL10n.t("font.tryout.placeholder", fallback: "输入自定义试字文本…"), text: $sampleText)
                        .textFieldStyle(.plain)
                        .font(.callout)
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5.5)
                        .background(
                            TroveGlassTokens.darkStageSurfaceFill,
                            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(TroveGlassTokens.darkStageBorder, lineWidth: 0.5)
                        )
                } else {
                    TextField(
                        TroveL10n.t("font.stage.glyph_search_placeholder", fallback: "搜索字符或 U+XXXX 码点…"),
                        text: $glyphSearch
                    )
                    .textFieldStyle(.plain)
                    .font(.callout)
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5.5)
                    .background(
                        TroveGlassTokens.darkStageSurfaceFill,
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(TroveGlassTokens.darkStageBorder, lineWidth: 0.5)
                    )
                }
            }

            if specimenMode != .glyphGrid {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        Text("OpenType")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .padding(.trailing, 2)
                        ForEach(FontOpenTypeFeaturePreset.presets) { preset in
                            let on = enabledFeatures.contains(preset.id)
                            Button {
                                if on { enabledFeatures.remove(preset.id) } else { enabledFeatures.insert(preset.id) }
                            } label: {
                                Text("\(localizedOpenTypeLabel(for: preset)) (\(preset.id))")
                                    .font(.caption2.weight(on ? .semibold : .regular))
                                    .foregroundStyle(on ? Color.white : Color.primary.opacity(0.82))
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3.5)
                                    .background(
                                        on ? Color.accentColor.opacity(0.86) : TroveGlassTokens.darkStageSurfaceFill,
                                        in: Capsule()
                                    )
                                    .overlay(
                                        Capsule().strokeBorder(
                                            on ? Color.accentColor.opacity(0.5) : TroveGlassTokens.darkStageBorder,
                                            lineWidth: 0.5
                                        )
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            } else {
                HStack(spacing: 6) {
                    ForEach(FontGlyphFilterCategory.allCases) { cat in
                        let on = (glyphCategory == cat)
                        Button(cat.label) {
                            glyphCategory = cat
                        }
                        .buttonStyle(.plain)
                        .font(.caption2.weight(on ? .semibold : .medium))
                        .foregroundStyle(on ? Color.white : Color.primary.opacity(0.82))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3.5)
                        .background(
                            on ? Color.accentColor.opacity(0.86) : TroveGlassTokens.darkStageSurfaceFill,
                            in: Capsule()
                        )
                    }
                    Spacer()
                    Text(
                        TroveL10n.f(
                            "font.stage.glyph_count_shown",
                            fallback: "显示 %d / %d 个码点 · 点按复制",
                            filteredGlyphScalars.count,
                            glyphScalars.count
                        )
                    )
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                }
            }
        }
    }

    @ViewBuilder
    private func specimenCanvasInner(
        current: FontFamilyMatrixEntry,
        fgColor: Color,
        subFgColor: Color,
        dividerColor: Color
    ) -> some View {
        switch specimenMode {
        case .waterfall:
            waterfallCanvas(
                current: current,
                fgColor: fgColor,
                subFgColor: subFgColor,
                dividerColor: dividerColor
            )
        case .paragraph:
            paragraphCanvas(
                current: current,
                fgColor: fgColor,
                subFgColor: subFgColor,
                dividerColor: dividerColor
            )
        case .glyphGrid:
            glyphGridCanvas(
                current: current,
                fgColor: fgColor,
                subFgColor: subFgColor,
                dividerColor: dividerColor
            )
        case .pairing:
            pairingWorkbenchCanvas(current: current)
        }
    }

    @ViewBuilder
    private func pairingWorkbenchCanvas(current: FontFamilyMatrixEntry) -> some View {
        let primaryTitle = context.domainMeta?.fontFamily ?? current.face.familyName
        let secondURL = pairedBodyFontURL ?? current.url
        let secondTitle = pairedBodyFontTitle.isEmpty ? primaryTitle : pairedBodyFontTitle
        let hURL = swapPairingRoles ? secondURL : current.url
        let hTitle = swapPairingRoles ? secondTitle : primaryTitle
        let bURL = swapPairingRoles ? current.url : secondURL
        let bTitle = swapPairingRoles ? primaryTitle : secondTitle

        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Text(TroveL10n.t("font.pairing.second_font_label", fallback: "配对字体:"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                if !libraryFontCandidates.isEmpty {
                    Picker(
                        "",
                        selection: Binding(
                            get: { pairedBodyFontURL?.path ?? "" },
                            set: { newPath in
                                if let match = libraryFontCandidates.first(where: { $0.path == newPath }) {
                                    pairedBodyFontURL = URL(fileURLWithPath: match.path)
                                    pairedBodyFontTitle = match.title
                                }
                            }
                        )
                    ) {
                        Text(TroveL10n.t("font.pairing.same_family", fallback: "当前字体自配对")).tag("")
                        ForEach(libraryFontCandidates) { cand in
                            Text(cand.title).tag(cand.path)
                        }
                    }
                    .pickerStyle(.menu)
                    .frame(maxWidth: 240)
                } else if isLoadingLibraryFonts {
                    ProgressView().controlSize(.mini)
                }

                Button {
                    TroveFilePanel.beginChooseFile(
                        title: TroveL10n.t("font.pairing.pick_file", fallback: "选择第二款配对字体文件…"),
                        allowedContentTypes: [.font]
                    ) { url in
                        pairedBodyFontURL = url
                        pairedBodyFontTitle = url.deletingPathExtension().lastPathComponent
                    }
                } label: {
                    Label(TroveL10n.t("font.pairing.pick_local", fallback: "本地字体…"), systemImage: "folder")
                        .font(.caption2)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)

            DualFontPairingStageView(
                headingURL: hURL,
                headingTitle: hTitle,
                bodyURL: bURL,
                bodyTitle: bTitle,
                onSwapFonts: { swapPairingRoles.toggle() },
                onToast: onToast
            )
            .padding(.horizontal, 8)
            .padding(.bottom, 8)
        }
    }

    private func loadLibraryFontsIfNeeded() {
        guard let lib = libHandle, libraryFontCandidates.isEmpty, !isLoadingLibraryFonts else { return }
        isLoadingLibraryFonts = true
        let selfPath = primaryURL.path
        let filter = vaultFilter
        Task.detached(priority: .utility) {
            var out: [LibraryFontCandidate] = []
            var seen = Set<String>()
            for ext in ["ttf", "otf", "ttc", "otc", "woff2", "woff"] {
                guard let q = lib.runQueryV2(q: filter.queryArg, ext: ext, sort: "mtime_desc") else { continue }
                let cap = min(q.total, 40)
                for pos in 0..<cap {
                    if out.count >= 40 { break }
                    guard let idx = q.itemIdx(at: pos) else { continue }
                    let brief = lib.itemBrief(itemIdx: idx)
                    guard filter.isAllowed(brief: brief),
                          let path = lib.originalPath(itemIdx: idx),
                          !path.isEmpty,
                          path != selfPath,
                          !ICloudPlatformService.isDataless(path: path),
                          FileManager.default.fileExists(atPath: path),
                          seen.insert(path).inserted
                    else { continue }
                    let title = brief?.name ?? URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
                    let id = lib.itemId(itemIdx: idx) ?? path
                    out.append(LibraryFontCandidate(id: id, title: title, path: path))
                }
            }
            let finalFonts = out
            await MainActor.run {
                libraryFontCandidates = finalFonts
                if pairedBodyFontURL == nil, let first = finalFonts.first {
                    pairedBodyFontURL = URL(fileURLWithPath: first.path)
                    pairedBodyFontTitle = first.title
                }
                isLoadingLibraryFonts = false
            }
        }
    }

    private func loadedSpecimenCanvasSection(
        current: FontFamilyMatrixEntry,
        fgColor: Color,
        subFgColor: Color,
        canvasBg: Color,
        dividerColor: Color
    ) -> some View {
        specimenCanvasInner(
            current: current,
            fgColor: fgColor,
            subFgColor: subFgColor,
            dividerColor: dividerColor
        )
        .background(canvasBg, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(TroveGlassTokens.darkStageBorder, lineWidth: 0.8)
        )
    }

    // MARK: - Mode 1: Waterfall Specimen Canvas

    @ViewBuilder
    private func waterfallCanvas(
        current: FontFamilyMatrixEntry,
        fgColor: Color,
        subFgColor: Color,
        dividerColor: Color
    ) -> some View {
        let face = current.face
        let preview = sampleText.isEmpty
            ? TroveL10n.t("font.tryout.default_sample", fallback: "Aa 永和九年 0123456789")
            : sampleText

        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                ForEach(Self.waterfallSizes, id: \.self) { pt in
                    let nsFont = LightboxFontInspector.makeNSFont(
                        from: face.descriptor,
                        size: pt,
                        variations: variationValues,
                        enabledFeatures: enabledFeatures
                    )
                    VStack(alignment: .leading, spacing: 4) {
                        Text("\(Int(pt)) pt")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(subFgColor)
                        Text(preview)
                            .font(Font(nsFont))
                            .foregroundStyle(fgColor)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if pt != Self.waterfallSizes.last {
                        Divider().overlay(dividerColor)
                    }
                }

                // Family Waterfall Comparison across all weights when multiple faces exist
                if entries.count > 1 {
                    Divider().overlay(dividerColor).padding(.vertical, 4)
                    Text(TroveL10n.t("font.stage.family_waterfall", fallback: "全家福字重对照 (26 pt)"))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(subFgColor)
                    ForEach(entries) { entry in
                        let rowFont = LightboxFontInspector.makeNSFont(from: entry.face.descriptor, size: 26)
                        Button {
                            selectedEntryId = entry.id
                            resetVariations(for: entry.face)
                        } label: {
                            HStack(alignment: .firstTextBaseline, spacing: 10) {
                                Text(entry.face.styleName)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(entry.id == current.id ? Color.accentColor : subFgColor)
                                    .frame(minWidth: 96, alignment: .leading)
                                Text(preview)
                                    .font(Font(rowFont))
                                    .foregroundStyle(fgColor)
                                    .lineLimit(1)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .padding(.vertical, 3)
                            .padding(.horizontal, 6)
                            .background(
                                entry.id == current.id ? Color.accentColor.opacity(0.14) : Color.clear,
                                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(18)
        }
    }

    // MARK: - Mode 2: Paragraph Typography Canvas

    @ViewBuilder
    private func paragraphCanvas(
        current: FontFamilyMatrixEntry,
        fgColor: Color,
        subFgColor: Color,
        dividerColor: Color
    ) -> some View {
        let face = current.face
        let bodyFont = LightboxFontInspector.makeNSFont(
            from: face.descriptor,
            size: CGFloat(paragraphSize),
            variations: variationValues,
            enabledFeatures: enabledFeatures
        )
        let leadFont = LightboxFontInspector.makeNSFont(
            from: face.descriptor,
            size: CGFloat(min(56.0, paragraphSize * 1.65)),
            variations: variationValues,
            enabledFeatures: enabledFeatures
        )
        let extraLineSpacing = max(0.0, CGFloat(paragraphSize) * CGFloat(paragraphLineHeight - 1.0))
        let para1 = TroveL10n.t(
            "font.stage.para.sample_zh",
            fallback: "永和九年，岁在癸丑，暮春之初，会于会稽山阴之兰亭，修禊事也。群贤毕至，少长咸集。此地有崇山峻岭，茂林修竹；又有清流激湍，映带左右，引以为流觞曲水，列坐其次。虽无丝竹管弦之盛，一觞一咏，亦足以畅叙幽情。"
        )
        let para2 = TroveL10n.t(
            "font.stage.para.sample_en",
            fallback: "Typography exists to honor content. Careful letter-spacing, balanced line height, and crisp OpenType kerning allow complex bilingual paragraphs, numerals (0123456789), and punctuation (“quotes” — em-dashes & ligatures: fi, fl) to breathe naturally on screen and in print."
        )

        VStack(spacing: 0) {
            // Paragraph metric controls
            HStack(spacing: 14) {
                HStack(spacing: 6) {
                    Text(TroveL10n.t("font.stage.para.size", fallback: "字号"))
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(subFgColor)
                    Slider(value: $paragraphSize, in: 11...48, step: 1)
                        .controlSize(.mini)
                        .frame(width: 96)
                    Text("\(Int(paragraphSize.rounded()))pt")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(subFgColor)
                        .frame(width: 34, alignment: .trailing)
                }

                HStack(spacing: 6) {
                    Text(TroveL10n.t("font.stage.para.tracking", fallback: "字距"))
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(subFgColor)
                    Slider(value: $paragraphTracking, in: -2.0...8.0, step: 0.2)
                        .controlSize(.mini)
                        .frame(width: 88)
                    Text(String(format: "%.1f", paragraphTracking))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(subFgColor)
                        .frame(width: 32, alignment: .trailing)
                }

                HStack(spacing: 6) {
                    Text(TroveL10n.t("font.stage.para.line_height", fallback: "行高"))
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(subFgColor)
                    Slider(value: $paragraphLineHeight, in: 1.0...2.4, step: 0.05)
                        .controlSize(.mini)
                        .frame(width: 88)
                    Text(String(format: "%.2f×", paragraphLineHeight))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(subFgColor)
                        .frame(minWidth: 38, alignment: .trailing)
                }

                Spacer()

                Button {
                    paragraphSize = 16.0
                    paragraphTracking = 0.0
                    paragraphLineHeight = 1.55
                } label: {
                    Text(TroveL10n.t("font.stage.reset_axes", fallback: "重置默认"))
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(Color.accentColor)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 10)

            Divider().overlay(dividerColor)

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if !sampleText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Text(sampleText)
                            .font(Font(leadFont))
                            .tracking(CGFloat(paragraphTracking))
                            .lineSpacing(extraLineSpacing * 0.65)
                            .foregroundStyle(fgColor)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }

                    Text(para1)
                        .font(Font(bodyFont))
                        .tracking(CGFloat(paragraphTracking))
                        .lineSpacing(extraLineSpacing)
                        .foregroundStyle(fgColor)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    Text(para2)
                        .font(Font(bodyFont))
                        .tracking(CGFloat(paragraphTracking))
                        .lineSpacing(extraLineSpacing)
                        .foregroundStyle(fgColor.opacity(0.92))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(22)
            }
        }
    }

    // MARK: - Mode 3: Unicode Glyph Grid Canvas

    @ViewBuilder
    private func glyphGridCanvas(
        current: FontFamilyMatrixEntry,
        fgColor: Color,
        subFgColor: Color,
        dividerColor: Color
    ) -> some View {
        let cellBg: Color = isLightCanvas ? Color.black.opacity(0.035) : Color.white.opacity(0.045)
        let glyphFont = LightboxFontInspector.makeNSFont(
            from: current.face.descriptor,
            size: 26,
            variations: variationValues,
            enabledFeatures: enabledFeatures
        )

        Group {
            if isLoadingGlyphs {
                VStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.regular)
                    Text(TroveL10n.t("font.stage.loading_glyphs", fallback: "正在提取字体字符表…"))
                        .font(.caption)
                        .foregroundStyle(subFgColor)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if filteredGlyphScalars.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "character.textbox")
                        .font(.title2)
                        .foregroundStyle(subFgColor)
                    Text(TroveL10n.t("font.stage.glyphs_empty", fallback: "当前筛选条件下无匹配字形"))
                        .font(.caption)
                        .foregroundStyle(subFgColor)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVGrid(
                        columns: [GridItem(.adaptive(minimum: 62, maximum: 76), spacing: 6)],
                        spacing: 6
                    ) {
                        ForEach(filteredGlyphScalars, id: \.self) { scalar in
                            let glyphStr = UnicodeScalar(scalar).map(String.init) ?? ""
                            let hexCode = String(format: "U+%04X", scalar)
                            Button {
                                copyGlyph(glyphStr, hexCode: hexCode)
                            } label: {
                                VStack(spacing: 3) {
                                    Text(glyphStr)
                                        .font(Font(glyphFont))
                                        .foregroundStyle(fgColor)
                                        .lineLimit(1)
                                        .frame(height: 36)
                                    Text(hexCode)
                                        .font(.system(size: 8.5, weight: .medium, design: .monospaced))
                                        .foregroundStyle(subFgColor)
                                        .lineLimit(1)
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 6)
                                .padding(.horizontal, 4)
                                .background(cellBg, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .strokeBorder(dividerColor, lineWidth: 0.5)
                                )
                            }
                            .buttonStyle(.plain)
                            .contextMenu {
                                Button(TroveL10n.t("font.stage.glyph_copy_char", fallback: "复制字符")) {
                                    copyGlyph(glyphStr, hexCode: hexCode)
                                }
                                Button(TroveL10n.f("font.stage.glyph_copy_codepoint", fallback: "复制码点 (%@)", hexCode)) {
                                    TrovePasteboard.copy(hexCode)
                                    onToast(TroveL10n.t("stage.toast.copied", fallback: "已复制到剪贴板"), .success)
                                }
                                let htmlEntity = String(format: "&#x%X;", scalar)
                                Button(TroveL10n.f("font.stage.glyph_copy_html", fallback: "复制 HTML 实体 (%@)", htmlEntity)) {
                                    TrovePasteboard.copy(htmlEntity)
                                    onToast(TroveL10n.t("stage.toast.copied", fallback: "已复制到剪贴板"), .success)
                                }
                            }
                        }
                    }
                    .padding(14)
                }
            }
        }
    }

    // MARK: - Inline Fallback Card (No Double Inspection)

    private var inlineFallbackCard: some View {
        let ext = primaryURL.pathExtension.lowercased()
        let upperExt = ext.isEmpty ? "FONT" : ext.uppercased()
        let fileExists = FileManager.default.fileExists(atPath: primaryURL.path)
        let fileSizeText: String? = {
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: primaryURL.path),
                  let bytes = attrs[.size] as? NSNumber,
                  bytes.int64Value > 0
            else { return nil }
            return ByteCountFormatter.string(fromByteCount: bytes.int64Value, countStyle: .file)
        }()
        let explanation: String = {
            switch ext {
            case "woff2":
                return TroveL10n.t(
                    "font.stage.fallback.woff2_note",
                    fallback: "无法从该 WOFF2 文件内存还原有效 SFNT 字形表，已回退 QuickLook 预览与 @font-face CSS 导出。"
                )
            case "eot":
                return TroveL10n.t(
                    "font.stage.fallback.eot_note",
                    fallback: "EOT 旧版嵌入式 Web 字体不受 macOS CoreText 原生解析支持，可使用 QuickLook 或默认应用查看。"
                )
            default:
                return TroveL10n.f(
                    "font.stage.fallback.generic_note",
                    fallback: "无法通过 CoreText 解析此 %@ 字体文件（可能格式受限或文件已损坏），以下提供系统 QuickLook 预览。",
                    upperExt
                )
            }
        }()

        return VStack(spacing: 16) {
            HStack(spacing: 10) {
                Image(systemName: "textformat")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 3) {
                    Text(primaryURL.lastPathComponent)
                        .font(.headline)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    HStack(spacing: 6) {
                        Text(upperExt)
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundStyle(.orange)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(Color.orange.opacity(0.16), in: Capsule())
                        if let fileSizeText {
                            Text(fileSizeText)
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                Spacer()
            }

            if fileExists {
                TroveEmbeddedQuickLookView(url: primaryURL)
                    .frame(minHeight: 240, maxHeight: 380)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(TroveGlassTokens.darkStageBorder, lineWidth: 0.75)
                    )
            }

            Text(explanation)
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 540)

            HStack(spacing: 10) {
                TroveGlassPillButton(
                    title: TroveL10n.t("font.stage.fallback.quicklook", fallback: "系统 QuickLook 预览"),
                    systemImage: "eye",
                    style: .accent,
                    action: onOpenQuickLook
                )

                TroveGlassPillButton(
                    title: TroveL10n.t("stage.action.open_default", fallback: "默认应用打开"),
                    systemImage: "arrow.up.forward.app",
                    style: .subtle,
                    action: onOpenDefaultApp
                )

                TroveGlassPillButton(
                    title: TroveL10n.t("font.action.copy_css_fontface", fallback: "复制 @font-face"),
                    systemImage: "chevron.left.forwardslash.chevron.right",
                    style: .subtle
                ) {
                    copyFallbackCSSFontFace()
                }
            }
        }
        .padding(24)
        .frame(maxWidth: 740)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(TroveGlassTokens.darkStageBorder, lineWidth: 0.8)
        )
    }

    // MARK: - Weight × Italic Matrix

    @ViewBuilder
    private var weightItalicMatrixBar: some View {
        let regularEntries = entries.filter { !$0.isItalic }
        let italicEntries = entries.filter { $0.isItalic }
        VStack(alignment: .leading, spacing: 5) {
            if !regularEntries.isEmpty {
                matrixRow(label: "Regular", items: regularEntries)
            }
            if !italicEntries.isEmpty {
                matrixRow(label: "Italic", items: italicEntries)
            }
        }
    }

    @ViewBuilder
    private func matrixRow(label: String, items: [FontFamilyMatrixEntry]) -> some View {
        HStack(spacing: 6) {
            Text(label)
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
                .frame(minWidth: 52, alignment: .leading)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 5) {
                    ForEach(items) { item in
                        let isSel = item.id == selectedEntryId
                        Button {
                            selectedEntryId = item.id
                            resetVariations(for: item.face)
                        } label: {
                            Text("\(item.weightValue) · \(item.face.styleName)")
                                .font(.caption2.weight(isSel ? .semibold : .regular))
                                .foregroundStyle(isSel ? Color.white : Color.primary)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3.5)
                                .background(
                                    isSel ? Color.accentColor : TroveGlassTokens.darkStageSurfaceFill,
                                    in: Capsule()
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    // MARK: - Actions & Helpers

    private func localizedOpenTypeLabel(for preset: FontOpenTypeFeaturePreset) -> String {
        switch preset.id {
        case "liga": return TroveL10n.t("font.ot.liga", fallback: "标准连字")
        case "dlig": return TroveL10n.t("font.ot.dlig", fallback: "装饰连字")
        case "tnum": return TroveL10n.t("font.ot.tnum", fallback: "等宽数字")
        case "onum": return TroveL10n.t("font.ot.onum", fallback: "旧式数字")
        case "smcp": return TroveL10n.t("font.ot.smcp", fallback: "小型大写")
        case "zero": return TroveL10n.t("font.ot.zero", fallback: "斜杠零")
        default: return preset.label
        }
    }

    private func copyGlyph(_ glyph: String, hexCode: String) {
        guard !glyph.isEmpty else { return }
        TrovePasteboard.copy(glyph)
        onToast(
            TroveL10n.f("font.stage.glyph_copied", fallback: "已复制字形「%@」(%@)", glyph, hexCode),
            .success
        )
    }

    private func toggleActivation() {
        let aid = context.itemId
        guard !aid.isEmpty else { return }
        if activationService.isActivated(assetId: aid) {
            let count = activationService.deactivate(assetId: aid)
            if count > 0 {
                onToast(TroveL10n.f("font.toast.deactivated", fallback: "已卸载临时字体（%d 个文件）", count), .info)
            } else {
                onToast(TroveL10n.t("font.toast.deactivated_released", fallback: "已解除当前字体的临时激活引用"), .info)
            }
        } else {
            let res = activationService.activate(fontURLs: activatableFamilyURLs, assetId: aid)
            switch res {
            case .success(let count):
                onToast(
                    TroveL10n.f("font.toast.activated", fallback: "已临时激活 %d 个字体文件（外部软件立即可见）", count),
                    .success
                )
            case .failure(let err):
                let severity: ToastSeverity = (err as? FontActivationError == .alreadyInstalledInSystem) ? .info : .error
                onToast(err.localizedDescription, severity)
            }
        }
    }

    private func cssFormatString(for ext: String, isVariable: Bool) -> String {
        let base: String = {
            switch ext {
            case "woff2": return "woff2"
            case "woff": return "woff"
            case "otf": return "opentype"
            case "eot": return "embedded-opentype"
            default: return "truetype"
            }
        }()
        return isVariable ? "format(\"\(base)\") tech(variations)" : "format(\"\(base)\")"
    }

    private func cssRule(for entry: FontFamilyMatrixEntry, familyName: String) -> String {
        let file = entry.url.lastPathComponent
        let ext = entry.url.pathExtension.lowercased()
        let wghtAxis = entry.face.variationAxes.first { $0.tag.lowercased() == "wght" }
        let wdthAxis = entry.face.variationAxes.first { $0.tag.lowercased() == "wdth" }
        let isVar = !entry.face.variationAxes.isEmpty
        let fmtSpec = cssFormatString(for: ext, isVariable: isVar)
        let weightLine: String
        if let wghtAxis, wghtAxis.maxValue > wghtAxis.minValue {
            weightLine = "  font-weight: \(Int(wghtAxis.minValue.rounded())) \(Int(wghtAxis.maxValue.rounded()));"
        } else {
            weightLine = "  font-weight: \(entry.weightValue);"
        }
        let stretchLine: String
        if let wdthAxis, wdthAxis.maxValue > wdthAxis.minValue {
            stretchLine = "\n  font-stretch: \(Int(wdthAxis.minValue.rounded()))% \(Int(wdthAxis.maxValue.rounded()))%;"
        } else {
            stretchLine = ""
        }
        let style = entry.isItalic ? "italic" : "normal"
        return """
        @font-face {
          font-family: "\(familyName)";
          src: url("./\(file)") \(fmtSpec);
        \(weightLine)\(stretchLine)
          font-style: \(style);
          font-display: swap;
        }
        """
    }

    private func copyCSSFontFace(entries targetEntries: [FontFamilyMatrixEntry]) {
        guard let first = targetEntries.first else { return }
        let fam = context.domainMeta?.fontFamily ?? first.face.familyName
        var seen = Set<String>()
        var rules: [String] = []
        for entry in targetEntries {
            let dedupKey = "\(entry.url.path)|\(entry.weightValue)|\(entry.isItalic)"
            guard seen.insert(dedupKey).inserted else { continue }
            rules.append(cssRule(for: entry, familyName: fam))
        }
        let css = rules.joined(separator: "\n\n")
        TrovePasteboard.copy(css)
        onToast(TroveL10n.t("stage.toast.copied", fallback: "已复制到剪贴板"), .success)
    }

    private func copyFallbackCSSFontFace() {
        let fam = context.domainMeta?.fontFamily ?? primaryURL.deletingPathExtension().lastPathComponent
        let file = primaryURL.lastPathComponent
        let ext = primaryURL.pathExtension.lowercased()
        let fmtSpec = cssFormatString(for: ext, isVariable: context.traits.contains(.variableFont))
        let css = """
        @font-face {
          font-family: "\(fam)";
          src: url("./\(file)") \(fmtSpec);
          font-weight: 400;
          font-style: normal;
          font-display: swap;
        }
        """
        TrovePasteboard.copy(css)
        onToast(TroveL10n.t("stage.toast.copied", fallback: "已复制到剪贴板"), .success)
    }

    private func resetVariations(for face: FontFaceDescriptorInfo) {
        var vals: [Int: Double] = [:]
        for axis in face.variationAxes {
            vals[axis.id] = axis.defaultValue
        }
        variationValues = vals
    }

    private func loadGlyphTableIfNeeded(for entry: FontFamilyMatrixEntry) {
        if glyphLoadedEntryId == entry.id && !glyphScalars.isEmpty {
            return
        }
        glyphTask?.cancel()
        isLoadingGlyphs = true
        let targetId = entry.id
        let descriptor = entry.face.descriptor
        glyphTask = Task.detached(priority: .userInitiated) {
            let ctFont = CTFontCreateWithFontDescriptor(descriptor, 24.0, nil)
            let extracted = Self.extractSupportedScalars(from: ctFont)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                glyphScalars = extracted
                glyphLoadedEntryId = targetId
                isLoadingGlyphs = false
            }
        }
    }

    private nonisolated static func extractSupportedScalars(from ctFont: CTFont) -> [UInt32] {
        let cfSet: CFCharacterSet = CTFontCopyCharacterSet(ctFont)
        var out: [UInt32] = []
        out.reserveCapacity(1024)
        if let bmpData = CFCharacterSetCreateBitmapRepresentation(nil, cfSet) as Data?, bmpData.count >= 8192 {
            bmpData.withUnsafeBytes { raw in
                guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                for byteIdx in 0..<8192 {
                    let b = ptr[byteIdx]
                    if b == 0 { continue }
                    let baseCp = UInt32(byteIdx << 3)
                    for bit: UInt32 in 0..<8 where (b & (1 << bit)) != 0 {
                        let cp = baseCp + bit
                        if cp < 0x21 || (cp >= 0x7F && cp <= 0x9F) || (cp >= 0xD800 && cp <= 0xDFFF) {
                            continue
                        }
                        if UnicodeScalar(cp) != nil {
                            out.append(cp)
                        }
                    }
                }
            }
        }
        // Scan SMP (Plane 1: symbols/emoji/math) and SIP (Plane 2: CJK Ext-B) only if populated
        for plane: CFIndex in 1...2 {
            guard CFCharacterSetHasMemberInPlane(cfSet, plane) else { continue }
            let start = UInt32(plane) << 16
            let end = start + 0xFFFF
            for cp in start...end {
                if CFCharacterSetIsLongCharacterMember(cfSet, UTF32Char(cp)), UnicodeScalar(cp) != nil {
                    out.append(cp)
                }
            }
        }
        return out
    }

    private func loadFamilyFaces() {
        loadTask?.cancel()
        glyphTask?.cancel()
        isLoading = true
        glyphScalars = []
        glyphLoadedEntryId = ""
        let primary = primaryURL
        let members = context.members

        loadTask = Task.detached(priority: .userInitiated) {
            var urlsToInspect: [(url: URL, weightHint: Int?)] = []
            var seen = Set<String>()
            if !members.isEmpty {
                for m in members {
                    if let p = m.resolvedPath, !p.isEmpty, seen.insert(p).inserted {
                        urlsToInspect.append((URL(fileURLWithPath: p), m.weightValue))
                    }
                }
            }
            if seen.insert(primary.path).inserted {
                urlsToInspect.insert((primary, nil), at: 0)
            }

            var built: [FontFamilyMatrixEntry] = []
            for pair in urlsToInspect.prefix(32) {
                if Task.isCancelled { return }
                guard let col = LightboxFontInspector.inspectIncludingWOFF2(url: pair.url, maxFaces: 16) else { continue }
                for face in col.faces {
                    let styleLow = face.styleName.lowercased()
                    let isItalic = styleLow.contains("italic") || styleLow.contains("oblique") || styleLow.contains("slant")
                    let weight = pair.weightHint ?? Self.inferWeight(fromStyle: styleLow)
                    built.append(FontFamilyMatrixEntry(
                        id: "\(pair.url.path)#\(face.id)",
                        url: pair.url,
                        weightValue: weight,
                        isItalic: isItalic,
                        face: face
                    ))
                }
            }
            built.sort { a, b in
                if a.isItalic != b.isItalic { return !a.isItalic }
                if a.weightValue != b.weightValue { return a.weightValue < b.weightValue }
                return a.face.styleName < b.face.styleName
            }
            guard !Task.isCancelled else { return }
            let finalEntries = built
            await MainActor.run {
                entries = finalEntries
                if let first = finalEntries.first {
                    selectedEntryId = first.id
                    resetVariations(for: first.face)
                    if specimenMode == .glyphGrid {
                        loadGlyphTableIfNeeded(for: first)
                    }
                }
                isLoading = false
            }
        }
    }

    private nonisolated static func inferWeight(fromStyle low: String) -> Int {
        if low.contains("hairline") || low.contains("thin") { return 100 }
        if low.contains("extralight") || low.contains("ultralight") { return 200 }
        if low.contains("light") { return 300 }
        if low.contains("medium") { return 500 }
        if low.contains("semibold") || low.contains("demibold") { return 600 }
        if low.contains("extrabold") || low.contains("ultrabold") { return 800 }
        if low.contains("bold") { return 700 }
        if low.contains("black") || low.contains("heavy") { return 900 }
        return 400
    }
}
