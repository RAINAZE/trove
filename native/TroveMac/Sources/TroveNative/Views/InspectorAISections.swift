import AppKit
import SwiftUI

struct ExpandedPromptWrapper: Identifiable {
    let id = UUID()
    let meta: ItemAIMetaInfo
}

struct AIGCFullPromptSheet: View {
    let aiMeta: ItemAIMetaInfo
    let appState: AppState
    let onClose: () -> Void

    @ViewState private var hoveredTokenIdx: Int? = nil

    private var promptTokens: [String] {
        aiMeta.prompt
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label(TroveL10n.t("inspector.s2.aigc_sheet.title", fallback: "AI 生成配方全文"), systemImage: "wand.and.stars")
                    .font(.headline)
                Spacer()
                if let gen = aiMeta.generator {
                    Text(gen)
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(TroveGlassTokens.rowSelectedFill, in: Capsule())
                }
                TroveGlassPillButton(title: TroveL10n.t("inspector.s2.common.done", fallback: "完成"), style: .subtle, compact: true, action: onClose)
                    .keyboardShortcut(.cancelAction)
            }

            TroveGlassDivider()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if !aiMeta.prompt.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(TroveL10n.t("inspector.s2.aigc_sheet.positive_prompt", fallback: "Positive Prompt（点按词元单条复制）"))
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                Spacer()
                                TroveGlassPillButton(title: TroveL10n.t("inspector.s2.aigc_sheet.copy_full_prompt", fallback: "复制完整 Prompt"), systemImage: "doc.on.doc", style: .subtle, compact: true) {
                                    TrovePasteboard.copy(aiMeta.prompt)
                                    appState.showToast(TroveL10n.t("inspector.s2.aigc_sheet.copied_full_prompt", fallback: "已复制完整 Prompt"))
                                }
                            }

                            Text(aiMeta.prompt)
                                .font(.callout)
                                .textSelection(.enabled)
                                .padding(10)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .troveRecessedWell(cornerRadius: TroveGlassTokens.controlRadius)

                            if promptTokens.count > 1 {
                                FlowLayout(spacing: 5, lineSpacing: 5) {
                                    ForEach(Array(promptTokens.prefix(60).enumerated()), id: \.offset) { idx, tok in
                                        let isWeighted = tok.contains(":") || tok.hasPrefix("(")
                                        let isHov = hoveredTokenIdx == idx
                                        Button {
                                            TrovePasteboard.copy(tok)
                                            appState.showToast(TroveL10n.f("inspector.s2.aigc_sheet.copied_token", fallback: "已复制词元：%@", tok))
                                        } label: {
                                            Text(tok)
                                                .font(.caption2)
                                                .foregroundStyle(isWeighted ? Color.accentColor : Color.primary)
                                                .padding(.horizontal, 7.5)
                                                .padding(.vertical, 3)
                                                .background(
                                                    isWeighted
                                                        ? Color.accentColor.opacity(isHov ? 0.22 : 0.14)
                                                        : (isHov ? TroveGlassTokens.recessedWellHoverFill : TroveGlassTokens.recessedWellFill),
                                                    in: Capsule()
                                                )
                                        }
                                        .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
                                        .onHover { hovering in
                                            hoveredTokenIdx = hovering ? idx : (hoveredTokenIdx == idx ? nil : hoveredTokenIdx)
                                        }
                                    }
                                }
                                .troveMotion(TroveMotion.hover, value: hoveredTokenIdx)
                            }
                        }
                    }

                    if !aiMeta.negativePrompt.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("Negative Prompt")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                Spacer()
                                TroveGlassPillButton(title: TroveL10n.t("inspector.s2.common.copy", fallback: "复制"), systemImage: "doc.on.doc", style: .subtle, compact: true) {
                                    TrovePasteboard.copy(aiMeta.negativePrompt)
                                    appState.showToast(TroveL10n.t("inspector.s2.ai.copied_neg_prompt", fallback: "已复制 Negative Prompt"))
                                }
                            }
                            Text(aiMeta.negativePrompt)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                                .padding(10)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .troveRecessedWell(cornerRadius: TroveGlassTokens.controlRadius)
                        }
                    }

                    if let raw = aiMeta.rawParamsText, !raw.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(TroveL10n.t("inspector.s2.aigc_sheet.raw_params", fallback: "原始生成参数"))
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                Spacer()
                                TroveGlassPillButton(title: TroveL10n.t("inspector.s2.aigc_sheet.copy_raw", fallback: "复制原文"), systemImage: "doc.on.doc", style: .subtle, compact: true) {
                                    TrovePasteboard.copy(raw)
                                    appState.showToast(TroveL10n.t("inspector.s2.aigc_sheet.copied_raw", fallback: "已复制原始生成参数"))
                                }
                            }
                            Text(raw)
                                .font(.caption.monospaced())
                                .textSelection(.enabled)
                                .padding(10)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .troveRecessedWell(cornerRadius: TroveGlassTokens.controlRadius)
                        }
                    }
                }
            }
        }
        .padding(18)
        .frame(width: 620, height: 520)
    }
}

// MARK: - Smart Culling & Local VLM Structured Understanding Card (v0.8.0)

struct InspectorSmartCullingAndVLMCard: View {
    @ObservedObject var appState: AppState
    @ObservedObject var smartCulling: SmartCullingEngine
    @ObservedObject var localVLM: LocalVLMHub
    let itemIdx: UInt32
    let itemId: String
    let aiAllowed: Bool
    var extendedMeta: WallCardExtendedMeta? = nil

    @ViewState private var isRunningSingleCulling: Bool = false
    @ViewState private var isRunningSingleVLM: Bool = false

    var body: some View {
        let metrics = smartCulling.metrics(for: itemId)
        let isBest = smartCulling.isBestShot(itemId)
        let vlmRec = localVLM.record(for: itemId)
        let hasSummaryData = (metrics != nil) || (vlmRec != nil) || (extendedMeta?.quality != nil) || (extendedMeta?.aiEnrichment != nil)

        InspectorDisclosureSection(
            TroveL10n.t("inspector.s2.culling.section", fallback: "AI 审片与画面理解"),
            initiallyExpanded: hasSummaryData,
            animationsEnabled: appState.displayOptions.enableAnimations,
            storageKey: "ai_culling_summary"
        ) {
            VStack(alignment: .leading, spacing: 12) {
                // 1. Smart Culling (0 MB Apple Vision Aesthetics + Sharpness + Blink + Best Shot)
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Label(TroveL10n.t("inspector.s2.culling.quality_label", fallback: "AI 审片质量"), systemImage: "wand.and.stars")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        if isBest {
                            Label("Best Shot", systemImage: "crown.fill")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.yellow)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.yellow.opacity(0.16), in: Capsule())
                        }
                    }

                    if let m = metrics {
                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(TroveL10n.t("inspector.s2.culling.aesthetics", fallback: "美学评分"))
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                                    .lineLimit(1)
                                Text("\(Int((m.aestheticNormalized * 100).rounded()))%")
                                    .font(.callout.monospacedDigit().weight(.semibold))
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)

                            VStack(alignment: .leading, spacing: 2) {
                                Text(TroveL10n.t("inspector.s2.culling.sharpness", fallback: "清晰度"))
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                                    .lineLimit(1)
                                Text("\(Int((m.sharpnessScore * 100).rounded()))%")
                                    .font(.callout.monospacedDigit().weight(.semibold))
                                    .foregroundStyle(m.isBlurry ? .orange : .primary)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)

                            VStack(alignment: .leading, spacing: 2) {
                                Text(TroveL10n.t("inspector.s2.culling.composite", fallback: "综合"))
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                                    .lineLimit(1)
                                Text("\(Int((m.compositeScore * 100).rounded()))")
                                    .font(.callout.monospacedDigit().weight(.semibold))
                                    .foregroundStyle(Color.accentColor)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(8)
                        .troveRecessedWell(cornerRadius: TroveGlassTokens.controlRadius)

                        if !m.alertBadges.isEmpty {
                            FlowLayout(spacing: 5, lineSpacing: 4) {
                                ForEach(m.alertBadges, id: \.self) { badge in
                                    let displayBadge: String = {
                                        switch badge {
                                        case "闭眼":
                                            return TroveL10n.t("inspector.s2.culling.badge_eyes_closed", fallback: "闭眼")
                                        case "模糊":
                                            return TroveL10n.t("inspector.s2.culling.badge_blurry", fallback: "模糊")
                                        case "截图/实用图":
                                            return TroveL10n.t("inspector.s2.culling.badge_utility", fallback: "截图/实用图")
                                        default:
                                            return badge
                                        }
                                    }()
                                    Label(displayBadge, systemImage: badge == "闭眼" ? "eye.slash" : (badge == "模糊" ? "aqi.medium" : "rectangle.dashed"))
                                        .font(.caption2.weight(.medium))
                                        .foregroundStyle(.orange)
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 2.5)
                                        .background(Color.orange.opacity(0.14), in: Capsule())
                                }
                            }
                        }
                    } else {
                        HStack(spacing: 8) {
                            Text(TroveL10n.t("inspector.s2.culling.not_analyzed", fallback: "尚未分析美学与清晰度"))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                            Spacer(minLength: 4)
                            if isRunningSingleCulling {
                                ProgressView()
                                    .controlSize(.mini)
                                    .frame(width: 44, height: 22)
                            } else {
                                TroveGlassPillButton(
                                    title: TroveL10n.t("inspector.s2.culling.evaluate_btn", fallback: "评估"),
                                    style: .subtle,
                                    isDisabled: !aiAllowed || isRunningSingleCulling,
                                    compact: true
                                ) {
                                    guard !isRunningSingleCulling else { return }
                                    isRunningSingleCulling = true
                                    Task { @MainActor in
                                        _ = await smartCulling.analyzeSingleItem(itemIdx: itemIdx, appState: appState)
                                        isRunningSingleCulling = false
                                    }
                                }
                            }
                        }
                    }
                }

                // 2. Local Scene Understanding (Caption / Style / Lighting / Mood / Shadow Tags)
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Label(TroveL10n.t("inspector.s2.vlm.title", fallback: "本地画面理解"), systemImage: "brain.head.profile")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        if isRunningSingleVLM {
                            HStack(spacing: 4) {
                                ProgressView().controlSize(.mini)
                                Text(TroveL10n.t("inspector.s2.vlm.analyzing", fallback: "分析中…"))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        } else {
                            TroveGlassPillButton(
                                title: vlmRec == nil
                                    ? TroveL10n.t("inspector.s2.vlm.analyze_btn", fallback: "分析画面")
                                    : TroveL10n.t("inspector.s2.vlm.reanalyze_btn", fallback: "重新分析"),
                                systemImage: "sparkles",
                                style: .subtle,
                                isDisabled: !aiAllowed || isRunningSingleVLM,
                                compact: true
                            ) {
                                guard !isRunningSingleVLM else { return }
                                isRunningSingleVLM = true
                                Task { @MainActor in
                                    defer { isRunningSingleVLM = false }
                                    do {
                                        _ = try await localVLM.enrichItem(itemIdx: itemIdx, appState: appState)
                                        appState.showToast(TroveL10n.t("inspector.s2.vlm.done_toast", fallback: "已完成本地画面理解"))
                                    } catch {
                                        appState.showToast(
                                            TroveL10n.f("inspector.s2.vlm.failed_toast", fallback: "画面分析失败：%@", error.localizedDescription),
                                            severity: .warning
                                        )
                                    }
                                }
                            }
                            .help(aiAllowed
                                ? TroveL10n.f("inspector.s2.vlm.analyze_tip", fallback: "调用本机 %@ 生成画面描述、风格与光影摘要（零外传）", localVLM.backend.shortLabel)
                                : TroveL10n.t("inspector.s2.vlm.privacy_blocked_tip", fallback: "受文件夹隐私边界限制，已禁止 AI 分析"))
                        }
                    }

                    let resolvedCaption = vlmRec?.caption.isEmpty == false ? vlmRec!.caption : (extendedMeta?.aiEnrichment?.caption ?? "")
                    let resolvedStyle = vlmRec?.style.isEmpty == false ? vlmRec!.style : (extendedMeta?.aiEnrichment?.style ?? "")
                    let resolvedLighting = vlmRec?.lighting.isEmpty == false ? vlmRec!.lighting : (extendedMeta?.aiEnrichment?.lighting ?? "")
                    let resolvedMood = vlmRec?.mood.isEmpty == false ? vlmRec!.mood : (extendedMeta?.aiEnrichment?.mood ?? "")
                    let hasUnderstanding = !resolvedCaption.isEmpty || !resolvedStyle.isEmpty || !resolvedLighting.isEmpty || !resolvedMood.isEmpty || !(vlmRec?.shadowTags.isEmpty ?? true)

                    if hasUnderstanding {
                        if !resolvedCaption.isEmpty {
                            Text(resolvedCaption)
                                .font(.caption)
                                .foregroundStyle(.primary)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(8)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .troveRecessedWell(cornerRadius: TroveGlassTokens.controlRadius)
                        }

                        let metaChips: [(String, String)] = [
                            (TroveL10n.t("inspector.s2.vlm.chip_style", fallback: "风格"), resolvedStyle),
                            (TroveL10n.t("inspector.s2.vlm.chip_lighting", fallback: "光影"), resolvedLighting),
                            (TroveL10n.t("inspector.s2.vlm.chip_mood", fallback: "氛围"), resolvedMood),
                        ].filter { !$0.1.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

                        if !metaChips.isEmpty {
                            FlowLayout(spacing: 5, lineSpacing: 4) {
                                ForEach(metaChips, id: \.0) { label, val in
                                    Button {
                                        if appState.lightboxItemIdx != nil {
                                            appState.closeLightbox()
                                        }
                                        appState.searchText = val
                                        appState.runQueryAndLayout()
                                    } label: {
                                        Text(TroveL10n.f("inspector.s2.vlm.chip_kv", fallback: "%@：%@", label, val))
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .padding(.horizontal, 7)
                                            .padding(.vertical, 2.5)
                                            .background(TroveGlassTokens.rowSelectedFill, in: Capsule())
                                    }
                                    .buttonStyle(.plain)
                                    .help(TroveL10n.f("inspector.s2.vlm.filter_chip_help", fallback: "点按按「%@」筛选相似画面", val))
                                }
                            }
                        }

                        if let shadowTags = vlmRec?.shadowTags, !shadowTags.isEmpty {
                            FlowLayout(spacing: 5, lineSpacing: 4) {
                                ForEach(shadowTags.prefix(10), id: \.self) { tag in
                                    Button {
                                        if appState.lightboxItemIdx != nil {
                                            appState.closeLightbox()
                                        }
                                        appState.searchText = tag
                                        appState.runQueryAndLayout()
                                    } label: {
                                        Text("#\(tag)")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .padding(.horizontal, 6.5)
                                            .padding(.vertical, 2)
                                            .background(TroveGlassTokens.recessedWellFill, in: Capsule())
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    } else {
                        Text(TroveL10n.t("inspector.s2.vlm.empty_hint", fallback: "点按「分析画面」调用本机模型生成非侵入式画面描述与风格/光影标签。"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }
}
