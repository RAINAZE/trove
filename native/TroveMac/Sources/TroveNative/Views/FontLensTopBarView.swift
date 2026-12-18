import SwiftUI

/// Layer-2 contextual Font Tryout Wall top bar embedded inside `ContentView.unifiedTopContextBand`
/// (strictly upholding the `<= 2` top floating glass layer red line).
struct FontLensTopBarView: View {
    let appState: AppState
    @ObservedObject var fontLens: FontLensState
    @ObservedObject var lensState: WorkspaceLensState
    let maxWidth: CGFloat

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: "textformat.size")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(Color.accentColor)
                .fixedSize()

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 7) {
                    // Global live tryout input (32ms debounced -> FontLiveWallCache generation bump)
                    TroveGlassTextField(
                        placeholder: TroveL10n.t("font.tryout.placeholder", fallback: "输入全局试字预览文本…"),
                        text: $fontLens.draftText,
                        font: .caption,
                        showsClearButton: true,
                        paddingH: 8,
                        paddingV: 3,
                        accessibilityLabelText: TroveL10n.t("font.tryout.placeholder", fallback: "全局试字文本")
                    )
                    .frame(width: maxWidth < 600 ? 140 : 210)

                    // 1-click sample text presets menu
                    Menu {
                        ForEach(Self.samplePresets) { preset in
                            Button {
                                fontLens.applySampleTextImmediately(preset.sample)
                            } label: {
                                HStack {
                                    Text(preset.title)
                                    if fontLens.liveText == preset.sample {
                                        Spacer()
                                        Image(systemName: "checkmark")
                                    }
                                }
                            }
                        }
                    } label: {
                        compactChip(
                            title: TroveL10n.t("font.tryout.presets", fallback: "预设"),
                            isActive: false
                        )
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help(TroveL10n.t("font.tryout.presets_tooltip", fallback: "切换常用试字预览预设"))

                    // Compact font point-size slider (14..144pt)
                    HStack(spacing: 4) {
                        Text("\(Int(fontLens.pointSize.rounded()))pt")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(width: 34, alignment: .trailing)
                        Slider(value: $fontLens.pointSize, in: 14...144, step: 2)
                            .controlSize(.mini)
                            .frame(width: 68)
                            .help(TroveL10n.t("font.tryout.size_tooltip", fallback: "调整试字墙预览字号"))
                    }
                    .fixedSize()

                    Divider().frame(height: 16)

                    // CJK coverage filter menu
                    Menu {
                        ForEach(FontCJKFilter.allCases) { opt in
                            Button {
                                fontLens.filters.cjk = opt
                                appState.runQueryAndLayout()
                            } label: {
                                HStack {
                                    Text(opt.label)
                                    if fontLens.filters.cjk == opt {
                                        Spacer()
                                        Image(systemName: "checkmark")
                                    }
                                }
                            }
                        }
                    } label: {
                        compactChip(
                            title: fontLens.filters.cjk == .all ? TroveL10n.t("font.badge.cjk", fallback: "中日韩") : fontLens.filters.cjk.label,
                            isActive: fontLens.filters.cjk != .all
                        )
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()

                    // Commercial license toggle pill
                    Button {
                        fontLens.filters.commercial.toggle()
                        appState.runQueryAndLayout()
                    } label: {
                        compactChip(
                            title: TroveL10n.t("font.badge.commercial_ok", fallback: "可商用"),
                            isActive: fontLens.filters.commercial
                        )
                    }
                    .buttonStyle(.plain)
                    .fixedSize()

                    // Font style classification menu
                    Menu {
                        ForEach(FontStyleFilter.allCases) { st in
                            Button {
                                fontLens.filters.style = st
                                appState.runQueryAndLayout()
                            } label: {
                                HStack {
                                    Text(st.label)
                                    if fontLens.filters.style == st {
                                        Spacer()
                                        Image(systemName: "checkmark")
                                    }
                                }
                            }
                        }
                    } label: {
                        compactChip(
                            title: fontLens.filters.style == .all ? TroveL10n.t("font.filter.style_short", fallback: "风格") : fontLens.filters.style.label,
                            isActive: fontLens.filters.style != .all
                        )
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()

                    // Reset active font filters button (wires FontLensState.resetFilters)
                    if fontLens.hasActiveFontFilters {
                        Button {
                            fontLens.resetFilters()
                            appState.runQueryAndLayout()
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help(TroveL10n.t("font.filter.reset", fallback: "重置字体筛选条件"))
                        .accessibilityLabel(TroveL10n.t("font.filter.reset", fallback: "重置字体筛选条件"))
                    }

                    // Family collapse / expand toggle (single source of truth synced to lensState.expandFontFamilies)
                    Toggle(TroveL10n.t("font.tryout.expand_family", fallback: "展开字族"), isOn: Binding(
                        get: { fontLens.expandFamilies },
                        set: { next in
                            fontLens.expandFamilies = next
                            appState.recomputeLayoutOnly()
                        }
                    ))
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                    .font(.caption)
                    .fixedSize()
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
        .onAppear {
            fontLens.shouldPersistPreferences = appState.shouldPersistUserPreferences
            fontLens.linkedLensState = lensState
            if lensState.expandFontFamilies != fontLens.expandFamilies {
                lensState.expandFontFamilies = fontLens.expandFamilies
            }
        }
    }

    private struct SamplePreset: Identifiable {
        let id: String
        let title: String
        let sample: String
    }

    private static var samplePresets: [SamplePreset] {
        [
            SamplePreset(
                id: "default",
                title: TroveL10n.t("font.preset.default", fallback: "默认中英混排"),
                sample: TroveL10n.t("font.tryout.default_sample", fallback: "永和九年，岁在癸丑 · The quick brown fox 0123456789")
            ),
            SamplePreset(
                id: "zh_classic",
                title: TroveL10n.t("font.preset.zh_classic", fallback: "中文经典"),
                sample: TroveL10n.t("font.preset.zh_classic_text", fallback: "永和九年，岁在癸丑，暮春之初，会于会稽山阴之兰亭")
            ),
            SamplePreset(
                id: "pangram",
                title: TroveL10n.t("font.preset.pangram", fallback: "Pangram 全字母"),
                sample: "The quick brown fox jumps over the lazy dog · Sphinx of black quartz, judge my vow"
            ),
            SamplePreset(
                id: "numerals",
                title: TroveL10n.t("font.preset.numerals", fallback: "数字 0123456789"),
                sample: "0123456789 ¥$€£ 2026-12-01 14:28:59 +98.76%"
            ),
            SamplePreset(
                id: "punctuation",
                title: TroveL10n.t("font.preset.punctuation", fallback: "标点符号"),
                sample: TroveL10n.t("font.preset.punctuation_text", fallback: "“引号”《书名》——… · !@#$%^&*()_+-=[]{}|;:',.<>?/ fi fl")
            ),
        ]
    }

    @ViewBuilder
    private func compactChip(title: String, isActive: Bool) -> some View {
        Text(title)
            .font(.system(size: 11, weight: isActive ? .semibold : .medium))
            .foregroundStyle(isActive ? Color.accentColor : Color.primary.opacity(0.85))
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(
                isActive ? Color.accentColor.opacity(0.16) : TroveGlassTokens.controlSurfaceFill,
                in: Capsule()
            )
            .overlay(
                Capsule()
                    .strokeBorder(isActive ? Color.accentColor.opacity(0.45) : TroveGlassTokens.specularBorder, lineWidth: 0.6)
            )
    }
}
