import AppKit
import SwiftUI

// MARK: - SP-1 Universal Appearances, External Backlinks (`asset_refs`) & Archive Preservation Card

struct InspectorAssetExternalRef: Identifiable, Equatable, Hashable, Sendable {
    let id: String
    let refKind: String
    let targetUri: String
    let title: String
    let note: String

    static func parse(dict: [String: Any]) -> InspectorAssetExternalRef? {
        guard let id = FFIJSON.nonEmptyStr(dict, "id"),
              let uri = FFIJSON.nonEmptyStr(dict, "targetUri", "target_uri", "uri")
        else { return nil }
        return InspectorAssetExternalRef(
            id: id,
            refKind: FFIJSON.nonEmptyStr(dict, "refKind", "ref_kind") ?? "external_ref",
            targetUri: uri,
            title: FFIJSON.str(dict, "title") ?? "",
            note: FFIJSON.str(dict, "note") ?? ""
        )
    }
}

struct InspectorAssetPreservationSummary: Equatable, Sendable {
    let preservationTier: Int
    let lastScrubStatus: String
    let lastScrubAtMs: Int64
    let c2paTrustStatus: String
    let formatAgingRisk: String
    let recommendedFormat: String?

    init(
        preservationTier: Int,
        lastScrubStatus: String,
        lastScrubAtMs: Int64,
        c2paTrustStatus: String,
        formatAgingRisk: String,
        recommendedFormat: String?
    ) {
        self.preservationTier = preservationTier
        self.lastScrubStatus = lastScrubStatus
        self.lastScrubAtMs = lastScrubAtMs
        self.c2paTrustStatus = c2paTrustStatus
        self.formatAgingRisk = formatAgingRisk
        self.recommendedFormat = recommendedFormat
    }

    init(detail: AssetPreservationDetailRecord, fallbackExt: String) {
        let primary = detail.entries.first(where: { $0.memberId.isEmpty }) ?? detail.entries.first
        let staticRisk = Self.staticFormatAgingRisk(forExt: detail.ext.isEmpty ? fallbackExt : detail.ext)
        self.preservationTier = Int(primary?.preservationTier ?? 0)
        self.lastScrubStatus = detail.lastScrubStatus.isEmpty
            ? (primary?.lastScrubStatus ?? "pending")
            : detail.lastScrubStatus
        self.lastScrubAtMs = detail.lastScrubAtMs != 0
            ? detail.lastScrubAtMs
            : (primary?.lastScrubAtMs ?? 0)
        self.c2paTrustStatus = detail.c2paTrustStatus.isEmpty
            ? (primary?.c2paTrustStatus ?? "none")
            : detail.c2paTrustStatus
        let unrated = ["unknown_extension", "unclassified_format"].contains(detail.formatObsolescence.reason)
        self.formatAgingRisk = unrated ? "unknown" : detail.formatObsolescence.risk.rawValue
        self.recommendedFormat = detail.formatObsolescence.recommendedTarget ?? staticRisk.recommended
    }

    static func parse(dict: [String: Any], fallbackExt: String) -> InspectorAssetPreservationSummary {
        let entries = FFIJSON.dictArray(dict, "entries") ?? []
        let primaryEntry = entries.first(where: { (FFIJSON.str($0, "memberId", "member_id") ?? "").isEmpty }) ?? entries.first
        let tier = FFIJSON.int(dict, "preservationTier", "preservation_tier")
            ?? primaryEntry.flatMap { FFIJSON.int($0, "preservationTier", "preservation_tier") }
            ?? 0
        let scrub = FFIJSON.nonEmptyStr(dict, "lastScrubStatus", "last_scrub_status")
            ?? primaryEntry.flatMap { FFIJSON.nonEmptyStr($0, "lastScrubStatus", "last_scrub_status") }
            ?? "pending"
        let scrubMs = FFIJSON.int64(dict, "lastScrubAtMs", "last_scrub_at_ms")
            ?? primaryEntry.flatMap { FFIJSON.int64($0, "lastScrubAtMs", "last_scrub_at_ms") }
            ?? 0
        let c2pa = FFIJSON.nonEmptyStr(dict, "c2paTrustStatus", "c2pa_trust_status")
            ?? primaryEntry.flatMap { FFIJSON.nonEmptyStr($0, "c2paTrustStatus", "c2pa_trust_status") }
            ?? "none"
        let obsDict = FFIJSON.dict(dict, "formatObsolescence", "format_obsolescence")
        let risk = FFIJSON.nonEmptyStr(dict, "formatObsolescenceRisk", "format_obsolescence_risk", "agingRisk")
            ?? obsDict.flatMap { FFIJSON.nonEmptyStr($0, "risk") }
            ?? Self.staticFormatAgingRisk(forExt: fallbackExt).risk
        let rec = FFIJSON.nonEmptyStr(dict, "recommendedFormat", "recommended_format")
            ?? obsDict.flatMap { FFIJSON.nonEmptyStr($0, "recommendedTarget", "recommended_target") }
            ?? Self.staticFormatAgingRisk(forExt: fallbackExt).recommended
        return InspectorAssetPreservationSummary(
            preservationTier: tier,
            lastScrubStatus: scrub,
            lastScrubAtMs: scrubMs,
            c2paTrustStatus: c2pa,
            formatAgingRisk: ["unknown_extension", "unclassified_format"].contains(obsDict?["reason"] as? String ?? "") ? "unknown" : risk,
            recommendedFormat: rec
        )
    }

    static func staticFormatAgingRisk(forExt rawExt: String) -> (risk: String, recommended: String?) {
        AssetTaxonomy.archivalGuidance(forExt: rawExt)
    }

    var scrubEvidence: String {
        guard lastScrubAtMs > 0 else { return TroveL10n.t("delivery.maint.notChecked", fallback: "本文件还没有巡检记录。") }
        let date = Date(timeIntervalSince1970: Double(lastScrubAtMs) / 1000)
        return TroveL10n.f("delivery.maint.scrub", fallback: "本文件上次巡检 %@", date.formatted(date: .abbreviated, time: .shortened))
    }
}

struct InspectorMoodboardAppearance: Identifiable, Equatable, Hashable, Sendable {
    var id: String { "\(boardId)|\(frameTitle ?? "")" }
    let boardId: String
    let boardName: String
    let frameTitle: String?
}

struct InspectorUniversalAppearancesSection: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var extendedMeta: ExtendedMetadataStore
    @ObservedObject private var cloudSync: CloudSyncStore
    @ObservedObject private var trailsStore: VisualTrailsStore
    let itemId: String
    let normExt: String
    let hasC2PAHint: Bool
    let animationsEnabled: Bool

    @MainActor
    init(
        appState: AppState,
        itemId: String,
        normExt: String,
        hasC2PAHint: Bool,
        animationsEnabled: Bool
    ) {
        self.appState = appState
        self._extendedMeta = ObservedObject(wrappedValue: appState.extendedMeta)
        self._cloudSync = ObservedObject(wrappedValue: appState.cloudSync)
        self._trailsStore = ObservedObject(wrappedValue: VisualTrailsStore.store(for: appState))
        self.itemId = itemId
        self.normExt = normExt
        self.hasC2PAHint = hasC2PAHint
        self.animationsEnabled = animationsEnabled
    }

    @ViewState private var externalRefs: [InspectorAssetExternalRef] = []
    @ViewState private var preservation: InspectorAssetPreservationSummary? = nil
    @ViewState private var serverBoardAppearances: [InspectorMoodboardAppearance] = []
    @ViewState private var showAddRefForm: Bool = false
    @ViewState private var newRefUriDraft: String = ""
    @ViewState private var newRefTitleDraft: String = ""
    @ViewState private var newRefKindDraft: String = "external_project"
    @ViewState private var newRefNoteDraft = ""
    @ViewState private var savingRef = false
    @ViewState private var refError: String?
    @ViewState private var draftAssetID = ""
    @ViewState private var showTrailsPopover: Bool = false

    private var localMoodboardAppearances: [InspectorMoodboardAppearance] {
        guard !itemId.isEmpty, !appState.isItemHiddenInLockedVault(itemId: itemId) else { return [] }
        var out: [InspectorMoodboardAppearance] = []
        for board in extendedMeta.doc.moodboards {
            let matchingNodes = board.items.filter { $0.itemId == itemId }
            guard !matchingNodes.isEmpty else { continue }
            let frames = board.items.filter { $0.kind == .frame }
            var foundFrameTitle: String? = nil
            for node in matchingNodes {
                let cx = node.x + node.w * 0.5
                let cy = node.y + node.h * 0.5
                if let f = frames.first(where: { cx >= $0.x && cx <= $0.x + $0.w && cy >= $0.y && cy <= $0.y + $0.h }) {
                    let cleanTitle = f.title.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !cleanTitle.isEmpty {
                        foundFrameTitle = cleanTitle
                        break
                    }
                }
            }
            out.append(InspectorMoodboardAppearance(
                boardId: board.id,
                boardName: board.name,
                frameTitle: foundFrameTitle
            ))
        }
        return out
    }

    private var mergedBoardAppearances: [InspectorMoodboardAppearance] {
        var seen = Set<String>()
        var merged: [InspectorMoodboardAppearance] = []
        for a in localMoodboardAppearances + serverBoardAppearances {
            if seen.insert(a.boardId).inserted {
                merged.append(a)
            }
        }
        return merged
    }

    private var trailAppearances: [(trail: VisualTrailRecord, stepCount: Int)] {
        guard !itemId.isEmpty, !appState.isItemHiddenInLockedVault(itemId: itemId) else { return [] }
        return trailsStore.trailsContaining(assetId: itemId)
    }

    private var totalAppearanceCount: Int {
        mergedBoardAppearances.count + trailAppearances.count + externalRefs.count
    }

    var body: some View {
        let boards = mergedBoardAppearances
        let trails = trailAppearances
        let effectivePreservation = preservation ?? InspectorAssetPreservationSummary(
            preservationTier: 0,
            lastScrubStatus: "pending",
            lastScrubAtMs: 0,
            c2paTrustStatus: hasC2PAHint ? "unverified" : "none",
            formatAgingRisk: InspectorAssetPreservationSummary.staticFormatAgingRisk(forExt: normExt).risk,
            recommendedFormat: InspectorAssetPreservationSummary.staticFormatAgingRisk(forExt: normExt).recommended
        )
        let shouldAutoExpand = totalAppearanceCount > 0 || effectivePreservation.formatAgingRisk == "legacy"

        Group {
            InspectorDisclosureSection(
                TroveL10n.t("inspector.v100.appearances.title", fallback: "谱系与出现位置"),
                initiallyExpanded: shouldAutoExpand,
                animationsEnabled: animationsEnabled
            ) {
            if totalAppearanceCount > 0 {
                Text("\(totalAppearanceCount)")
                    .font(.caption2.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(TroveGlassTokens.recessedWellFill, in: Capsule())
            }
        } content: {
            VStack(alignment: .leading, spacing: 10) {
                // 1. Moodboards & Frames
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Label(
                            TroveL10n.t("inspector.v100.appearances.boards", fallback: "所在情绪板"),
                            systemImage: "rectangle.3.group"
                        )
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        Spacer()
                        Text("\(boards.count)")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.tertiary)
                    }
                    if boards.isEmpty {
                        Text(TroveL10n.t("inspector.v100.appearances.boards_empty", fallback: "尚未加入任何情绪板"))
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    } else {
                        FlowLayout(spacing: 4, lineSpacing: 4) {
                            ForEach(boards) { app in
                                Button {
                                    if appState.lightboxItemIdx != nil {
                                        appState.closeLightbox()
                                    }
                                    appState.activeMoodboardId = app.boardId
                                    appState.setScope(.moodboards, pushHistory: true)
                                } label: {
                                    HStack(spacing: 4) {
                                        Image(systemName: "rectangle.3.group")
                                            .font(.caption2)
                                        Text(app.frameTitle.map { "\(app.boardName) · \($0)" } ?? app.boardName)
                                            .font(.caption2.weight(.medium))
                                            .lineLimit(1)
                                    }
                                    .foregroundStyle(Color.accentColor)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(Color.accentColor.opacity(0.11), in: Capsule())
                                }
                                .buttonStyle(.plain)
                                .help(TroveL10n.f("inspector.v100.appearances.open_board_help", fallback: "前往情绪板「%@」", app.boardName))
                            }
                        }
                    }
                }

                // 2. Visual Trails
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Label(
                            TroveL10n.t("inspector.v100.appearances.trails", fallback: "视觉轨迹"),
                            systemImage: "point.topleft.down.curvedto.point.bottomright.up"
                        )
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        Spacer()
                        Button {
                            _ = trailsStore.addStep(assetId: itemId, appState: appState)
                            appState.showToast(TroveL10n.t("trails.toast.added_asset", fallback: "已记录至当前视觉轨迹"))
                        } label: {
                            Label(TroveL10n.t("inspector.v100.appearances.add_trail", fallback: "加入轨迹"), systemImage: "plus")
                                .font(.caption2.weight(.medium))
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(Color.accentColor)
                        .disabled(!appState.isWritable || savingRef)
                        .help(appState.isWritable
                            ? TroveL10n.t("inspector.v100.appearances.add_trail_help", fallback: "将此素材追加到当前活跃视觉轨迹")
                            : appState.readOnlyReasonMessage)

                        Button {
                            showTrailsPopover.toggle()
                        } label: {
                            Image(systemName: "sidebar.right")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help(TroveL10n.t("trails.open_drawer_help", fallback: "打开视觉轨迹面板"))
                        .accessibilityLabel(TroveL10n.t("trails.open_drawer_help", fallback: "打开视觉轨迹面板"))
                        .popover(isPresented: $showTrailsPopover, arrowEdge: .leading) {
                            VisualTrailsDrawerView(appState: appState) {
                                showTrailsPopover = false
                            }
                        }
                    }
                    if trails.isEmpty {
                        Text(TroveL10n.t("inspector.v100.appearances.trails_empty", fallback: "尚未收录于视觉轨迹"))
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    } else {
                        FlowLayout(spacing: 4, lineSpacing: 4) {
                            ForEach(trails, id: \.trail.id) { entry in
                                Button {
                                    trailsStore.activeTrailId = entry.trail.id
                                    showTrailsPopover = true
                                } label: {
                                    HStack(spacing: 4) {
                                        Image(systemName: "point.topleft.down.curvedto.point.bottomright.up")
                                            .font(.caption2)
                                        Text("\(entry.trail.name) (\(entry.stepCount))")
                                            .font(.caption2.weight(.medium))
                                            .lineLimit(1)
                                    }
                                    .foregroundStyle(Color.purple)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(Color.purple.opacity(0.11), in: Capsule())
                                }
                                .buttonStyle(.plain)
                                .help(TroveL10n.f("inspector.v100.appearances.open_trail_help", fallback: "查看视觉轨迹「%@」", entry.trail.name))
                            }
                        }
                    }
                }

                // 3. External Project Backlinks (`asset_refs`)
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Label(
                            TroveL10n.t("inspector.v100.appearances.ext_refs", fallback: "外部工程反链"),
                            systemImage: "arrow.up.right.square"
                        )
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        Spacer()
                        Button {
                            showAddRefForm.toggle()
                        } label: {
                            Label(TroveL10n.t("inspector.v100.appearances.add_ref", fallback: "添加反链"), systemImage: "plus")
                                .font(.caption2.weight(.medium))
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(Color.accentColor)
                        .disabled(!appState.isWritable)
                        .help(appState.isWritable
                            ? TroveL10n.t("inspector.v100.appearances.add_ref_help", fallback: "记录 Obsidian、Figma、Blender 等外部文档引用")
                            : appState.readOnlyReasonMessage)
                    }

                    if let refError {
                        Text(refError).font(.caption).foregroundStyle(.orange).textSelection(.enabled)
                    }
                    if showAddRefForm {
                        VStack(alignment: .leading, spacing: 6) {
                            if !newRefNoteDraft.isEmpty {
                                Text(newRefNoteDraft).font(.caption).foregroundStyle(.secondary)
                            }
                            TextField(
                                TroveL10n.t("inspector.v100.appearances.ref_uri_ph", fallback: "目标 URI（如 obsidian://... 或 figma://...）"),
                                text: $newRefUriDraft
                            )
                            .disabled(newRefKindDraft == "archival_copy")
                            .textFieldStyle(.roundedBorder)
                            .font(.caption2)
                            TextField(
                                TroveL10n.t("inspector.v100.appearances.ref_title_ph", fallback: "标题或工程名（可选）"),
                                text: $newRefTitleDraft
                            )
                            .textFieldStyle(.roundedBorder)
                            .font(.caption2)
                            HStack(spacing: 8) {
                                Spacer()
                                Button(TroveL10n.t("common.cancel", fallback: "取消"), role: .cancel) {
                                    clearRefDraft()
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                                Button(refError == nil ? TroveL10n.t("common.save", fallback: "保存") : TroveL10n.t("delivery.maint.retry", fallback: "重试保存")) {
                                    addExternalRef()
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.mini)
                                .disabled(newRefUriDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !appState.isWritable)
                            }
                        }
                        .disabled(savingRef)
                        .padding(8)
                        .troveRecessedWell(cornerRadius: TroveGlassTokens.controlRadius)
                    }

                    if externalRefs.isEmpty {
                        Text(TroveL10n.t("inspector.v100.appearances.ext_refs_empty", fallback: "暂无外部工程或文档引用记录"))
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    } else {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(externalRefs) { ref in
                                HStack(spacing: 6) {
                                    Image(systemName: iconForRefUri(ref.targetUri))
                                        .font(.caption2)
                                        .foregroundStyle(Color.cyan)
                                        .frame(width: 14)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(ref.title.isEmpty ? ref.targetUri : ref.title)
                                            .font(.caption2.weight(.medium))
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                        if !ref.note.isEmpty {
                                            Text(ref.note).font(.caption2).foregroundStyle(.secondary)
                                        }
                                        if !ref.title.isEmpty {
                                            Text(ref.targetUri)
                                                .font(.caption2.monospaced())
                                                .foregroundStyle(.tertiary)
                                                .lineLimit(1)
                                                .truncationMode(.middle)
                                        }
                                    }
                                    Spacer(minLength: 4)
                                    if ref.refKind == "archival_copy", let url = URL(string: ref.targetUri), url.isFileURL {
                                        Button {
                                            NSWorkspace.shared.activateFileViewerSelecting([url])
                                        } label: {
                                            Image(systemName: "folder")
                                        }.buttonStyle(.plain).help(TroveL10n.t("common.reveal_finder", fallback: "在 Finder 中显示"))
                                    } else if let openURL = Self.safeOpenableExternalRefURL(ref.targetUri) {
                                        Button {
                                            NSWorkspace.shared.open(openURL)
                                        } label: {
                                            Image(systemName: "arrow.up.right.square")
                                                .font(.caption2)
                                                .foregroundStyle(Color.accentColor)
                                        }
                                        .buttonStyle(.plain)
                                        .help(TroveL10n.t("inspector.v100.appearances.open_uri_help", fallback: "打开外部引用"))
                                        .accessibilityLabel(TroveL10n.t("inspector.v100.appearances.open_uri_help", fallback: "打开外部引用"))
                                    }
                                    Button {
                                        TrovePasteboard.copy(ref.targetUri)
                                        appState.showToast(TroveL10n.t("inspector.v100.appearances.copied_uri", fallback: "已复制引用地址"))
                                    } label: {
                                        Image(systemName: "doc.on.doc")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                    .buttonStyle(.plain)
                                    .help(TroveL10n.t("inspector.v100.appearances.copy_uri_help", fallback: "复制引用 URI"))
                                    .accessibilityLabel(TroveL10n.t("inspector.v100.appearances.copy_uri_help", fallback: "复制引用 URI"))

                                    Button(role: .destructive) {
                                        deleteExternalRef(ref)
                                    } label: {
                                        Image(systemName: "xmark")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                    .buttonStyle(.plain)
                                    .disabled(!appState.isWritable || savingRef)
                                    .help(TroveL10n.t("inspector.v100.appearances.delete_ref_help", fallback: "移除此反链"))
                                    .accessibilityLabel(TroveL10n.t("inspector.v100.appearances.delete_ref_help", fallback: "移除此反链"))
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(TroveGlassTokens.recessedWellFill, in: RoundedRectangle(cornerRadius: TroveGlassTokens.chipRadius, style: .continuous))
                            }
                        }
                    }
                }

                TroveGlassDivider()

                // 4. Archive Preservation & Format Aging Card (C2PA provenance lives canonically in Hero & C2PA Section — no duplicate pill!)
                preservationCard(summary: effectivePreservation)
            }
        }
        .id("appearances-disc-\(itemId)-\(shouldAutoExpand ? 1 : 0)")
        }
        .task(id: "\(appState.libraryPath)|\(itemId)|\(appState.libHandle?.rev ?? 0)") {
            if draftAssetID != itemId {
                draftAssetID = itemId
                clearRefDraft()
                savingRef = false
            }
            trailsStore.reload(for: appState)
            await loadAppearancesAndPreservation()
        }
    }

    private func preservationCard(summary: InspectorAssetPreservationSummary) -> some View {
        let scrubVisual: (label: String, tint: Color, icon: String) = {
            switch summary.lastScrubStatus.lowercased() {
            case "ok", "verified", "clean":
                return (TroveL10n.t("inspector.v100.pres.scrub_ok", fallback: "校验完好"), .green, "checkmark.circle.fill")
            case "corrupted", "mismatch", "failed":
                return (TroveL10n.t("inspector.v100.pres.scrub_corrupt", fallback: "检测到异常"), .red, "exclamationmark.triangle.fill")
            default:
                return (TroveL10n.t("inspector.v100.pres.scrub_pending", fallback: "待巡检"), .secondary, "clock")
            }
        }()
        let riskVisual: (label: String, tint: Color) = {
            switch summary.formatAgingRisk.lowercased() {
            case "legacy":
                return (TroveL10n.t("inspector.v100.pres.risk_legacy", fallback: "高危老旧格式"), .red)
            case "high":
                return (TroveL10n.t("inspector.v100.pres.risk_high", fallback: "专有格式风险"), .orange)
            case "moderate":
                return (TroveL10n.t("inspector.v100.pres.risk_moderate", fallback: "中度演进风险"), .blue)
            case "low":
                return (TroveL10n.t("delivery.maint.low", fallback: "较低风险"), .green)
            default:
                return (TroveL10n.t("delivery.maint.noRating", fallback: "暂无评级"), .secondary)
            }
        }()

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Label(
                    TroveL10n.t("inspector.v100.pres.title", fallback: "档案保存与格式巡检"),
                    systemImage: "archivebox"
                )
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
                Spacer(minLength: 4)
                Label(scrubVisual.label, systemImage: scrubVisual.icon)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(scrubVisual.tint)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                    .background(scrubVisual.tint.opacity(0.12), in: Capsule())
            }

            HStack(spacing: 6) {
                Text(TroveL10n.t("inspector.v100.pres.format_aging", fallback: "格式老化评级"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 4)
                Text(riskVisual.label)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(riskVisual.tint)
                if let rec = summary.recommendedFormat, !rec.isEmpty {
                    Text("→ \(rec)")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                }
            }
            Text(summary.formatAgingRisk == "unknown" ? TroveL10n.t("delivery.maint.unknown", fallback: "格式表尚未收录此扩展名，无法评定长期兼容性。") : TroveL10n.f("delivery.maint.basis", fallback: "根据 %@ 格式的兼容性与软件支持情况估算。", normExt.uppercased()))
                .font(.caption2).foregroundStyle(.secondary)
            Text(summary.scrubEvidence)
                .font(.caption2).foregroundStyle(.secondary)
            Button(TroveL10n.t("delivery.maint.archive", fallback: "关联归档副本…")) {
                guard let url = TroveFilePanel.chooseFile(message: TroveL10n.t("delivery.maint.archiveHelp", fallback: "保留原件，关联一个已有的浏览副本，并记录当前文件的巡检状态。"), prompt: TroveL10n.t("delivery.maint.archiveTarget", fallback: "选取浏览副本")) else { return }
                if let idx = appState.itemIndex(forItemId: itemId),
                   let path = appState.libHandle?.originalPath(itemIdx: idx),
                   ImportPipelineController.canonicalNormalizedPath(URL(fileURLWithPath: path)) == ImportPipelineController.canonicalNormalizedPath(url) {
                    appState.showToast(TroveL10n.t("delivery.maint.sourceMatch", fallback: "请选择与原件不同的浏览副本。"), severity: .warning)
                    return
                }
                newRefKindDraft = "archival_copy"
                newRefUriDraft = url.absoluteString
                newRefTitleDraft = TroveL10n.f("delivery.maint.association", fallback: "浏览副本 %@", url.lastPathComponent)
                newRefNoteDraft = [summary.scrubEvidence, scrubVisual.label, riskVisual.label].joined(separator: " · ")
                showAddRefForm = true
                refError = nil
            }
            .controlSize(.small)
            .disabled(!appState.isWritable || savingRef || showAddRefForm)
            .help(appState.isWritable ? TroveL10n.t("delivery.maint.archiveHelp", fallback: "保留原件，关联一个已有的浏览副本，并记录当前文件的巡检状态。") : appState.readOnlyReasonMessage)
        }
        .padding(8)
        .troveRecessedWell(cornerRadius: TroveGlassTokens.controlRadius)
    }

    private func loadAppearancesAndPreservation() async {
        externalRefs = []
        preservation = nil
        serverBoardAppearances = []
        guard !itemId.isEmpty,
              !appState.isItemHiddenInLockedVault(itemId: itemId),
              let lib = appState.libHandle
        else { return }
        let iid = itemId
        let extSnap = normExt

        let loaded: (
            refs: [InspectorAssetExternalRef],
            boards: [InspectorMoodboardAppearance],
            pres: InspectorAssetPreservationSummary?
        ) = await Task.detached(priority: .utility) {
            var refs: [InspectorAssetExternalRef] = []
            var boards: [InspectorMoodboardAppearance] = []
            var pres: InspectorAssetPreservationSummary? = nil

            if let appearances = lib.getAssetAppearances(assetId: iid) {
                refs = appearances.assetRefs.map { ref in
                    InspectorAssetExternalRef(
                        id: ref.id,
                        refKind: ref.refKind.isEmpty ? "external_ref" : ref.refKind,
                        targetUri: ref.targetUri,
                        title: ref.title,
                        note: ref.note
                    )
                }
                boards = appearances.moodboards.map { row in
                    InspectorMoodboardAppearance(
                        boardId: row.boardId,
                        boardName: row.boardName.isEmpty ? row.boardId : row.boardName,
                        frameTitle: nil
                    )
                }
            }
            if refs.isEmpty, let refRaw = lib.workflowGet(section: "asset_refs:\(iid)"), FFIJSON.isSuccess(refRaw) {
                let d = FFIJSON.unwrapData(refRaw)
                if let refRows = FFIJSON.dictArray(d, "refs", "asset_refs", "assetRefs", "items") {
                    refs = refRows.compactMap(InspectorAssetExternalRef.parse(dict:))
                }
            }
            if let presDetail = lib.getAssetPreservation(assetId: iid) {
                pres = InspectorAssetPreservationSummary(detail: presDetail, fallbackExt: extSnap)
            } else if let presRaw = lib.workflowGet(section: "preservation:\(iid)"), FFIJSON.isSuccess(presRaw) {
                let d = FFIJSON.unwrapData(presRaw)
                let obj = FFIJSON.dict(d, "preservation", "record") ?? d
                pres = InspectorAssetPreservationSummary.parse(dict: obj, fallbackExt: extSnap)
            }
            return (refs, boards, pres)
        }.value

        guard !Task.isCancelled, appState.libHandle === lib, draftAssetID == iid else { return }
        externalRefs = loaded.refs
        serverBoardAppearances = loaded.boards
        preservation = loaded.pres
    }

    private func clearRefDraft() {
        newRefUriDraft = ""
        newRefTitleDraft = ""
        newRefNoteDraft = ""
        newRefKindDraft = "external_project"
        refError = nil
        showAddRefForm = false
    }

    private func addExternalRef() {
        let uri = newRefUriDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !savingRef, !uri.isEmpty, let lib = appState.libHandle,
              !appState.isItemHiddenInLockedVault(itemId: itemId) else { return }
        let iid = itemId
        let kind = newRefKindDraft
        let payload: [String: Any] = [
            "id": "aref_\(UUID().uuidString)", "assetId": iid, "refKind": kind, "targetUri": uri,
            "title": newRefTitleDraft.trimmingCharacters(in: .whitespacesAndNewlines), "note": newRefNoteDraft
        ]
        savingRef = true
        Task { @MainActor in
            let outcome = await appState.runSerializedWriteAsync(refreshQuery: false) { handle, _ in
                handle.workflowMutate(op: "asset_ref.upsert", payload: payload)
            }
            guard appState.libHandle === lib, draftAssetID == iid else { return }
            savingRef = false
            guard outcome?.ok == true else {
                refError = [TroveL10n.t("delivery.maint.refFailed", fallback: "未能保存反链，草稿已保留。"), outcome?.errorMessage].compactMap { $0 }.joined(separator: " ")
                showAddRefForm = true
                return
            }
            clearRefDraft()
            await loadAppearancesAndPreservation()
            guard appState.libHandle === lib, draftAssetID == iid else { return }
            appState.showToast(kind == "archival_copy" ? TroveL10n.t("delivery.maint.archiveSaved", fallback: "原件与浏览副本已关联")
                : TroveL10n.t("inspector.v100.appearances.ref_saved", fallback: "已记录外部工程反链"))
        }
    }

    private func deleteExternalRef(_ ref: InspectorAssetExternalRef) {
        guard !savingRef, let lib = appState.libHandle, !appState.isItemHiddenInLockedVault(itemId: itemId) else { return }
        let iid = itemId
        savingRef = true
        Task { @MainActor in
            let outcome = await appState.runSerializedWriteAsync(refreshQuery: false) { handle, _ in
                handle.workflowMutate(op: "asset_ref.delete", payload: ["id": ref.id])
            }
            guard appState.libHandle === lib, draftAssetID == iid else { return }
            savingRef = false
            guard outcome?.ok == true else {
                refError = outcome?.errorMessage ?? TroveL10n.t("delivery.maint.refDeleteFail", fallback: "未能移除反链，请重试。")
                return
            }
            refError = nil
            externalRefs.removeAll { $0.id == ref.id }
        }
    }

    private static let allowedExternalRefSchemes: Set<String> = [
        "http", "https", "obsidian", "figma", "notion", "craftdocs", "bear",
        "things", "linear", "slack", "vscode", "cursor", "trove", "eagle",
        "raycast", "x-devonthink-item", "hook", "craft"
    ]

    private static func safeOpenableExternalRefURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              allowedExternalRefSchemes.contains(scheme)
        else { return nil }
        return url
    }

    private func iconForRefUri(_ uri: String) -> String {
        let low = uri.lowercased()
        if low.hasPrefix("obsidian://") { return "doc.text" }
        if low.hasPrefix("figma://") || low.contains("figma.com") { return "rectangle.3.group" }
        if low.hasPrefix("http://") || low.hasPrefix("https://") { return "globe" }
        return "arrow.up.right.square"
    }
}
