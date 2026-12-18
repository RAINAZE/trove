import AppKit
import SwiftUI

// MARK: - Phase 3 & 4 Domain Inspector Sections (D4 3D/PBR, D5 Tools/AI, D7 Text/Links, D8 Web/Archive)

struct InspectorSpatial3DSection: View {
    let appState: AppState
    let itemIdx: UInt32
    let normExt: String
    let compoundKind: CompoundKind
    let domainMeta: AssetDomainMetaRecord?
    let traits: AssetTraits
    let animationsEnabled: Bool
    var isInLightboxStage: Bool = false

    private var pbrSlotNames: [String] {
        let mask = domainMeta?.pbrSlotsMask ?? 0
        let pairs: [(Int, String)] = [
            (0, "Albedo"), (1, "Normal"), (2, "Roughness"),
            (3, "Metallic"), (4, "AO"), (5, "Height"), (6, "Emissive"),
        ]
        return pairs.compactMap { (bit, label) in (mask & (1 << bit)) != 0 ? label : nil }
    }

    var body: some View {
        InspectorDisclosureSection(
            TroveL10n.t("inspector.spatial3d.title", fallback: "3D、材质与空间属性"),
            animationsEnabled: animationsEnabled
        ) {
            if let tris = domainMeta?.meshTriangles, tris > 0 {
                Text(tris >= 1000 ? String(format: "%.1fk", Double(tris) / 1000.0) : "\(tris)")
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(TroveGlassTokens.recessedWellFill, in: Capsule())
            }
        } content: {
            VStack(alignment: .leading, spacing: 6) {
                if let tris = domainMeta?.meshTriangles, tris > 0 {
                    InspectorDomainKVRow(TroveL10n.t("inspector.spatial3d.triangles", fallback: "三角面数"), NumberFormatter.localizedString(from: NSNumber(value: tris), number: .decimal))
                }
                if let mats = domainMeta?.meshMaterials, mats > 0 {
                    InspectorDomainKVRow(TroveL10n.t("inspector.spatial3d.materials", fallback: "材质数量"), "\(mats)")
                }
                if !pbrSlotNames.isEmpty {
                    InspectorDomainKVRow(TroveL10n.t("inspector.spatial3d.pbr_slots", fallback: "PBR 贴图槽位"), "\(pbrSlotNames.count)")
                }
                FlowLayout(spacing: 4, lineSpacing: 4) {
                    if compoundKind == .pbrMaterialSet || traits.contains(.pbrMaterial) {
                        InspectorDomainChip("PBR", monospaced: true)
                    }
                    if traits.contains(.hdri360) || normExt == "hdr" {
                        InspectorDomainChip("360° HDRI")
                    }
                    if traits.contains(.gaussianSplat) || normExt == "splat" {
                        InspectorDomainChip("3DGS", monospaced: true)
                    }
                    if traits.contains(.rigged3D) {
                        InspectorDomainChip("Rigged")
                    }
                    ForEach(pbrSlotNames, id: \.self) { slot in
                        InspectorDomainChip(slot)
                    }
                }
                if !isInLightboxStage && appState.lightboxItemIdx != itemIdx {
                    InspectorStageOpenButton(
                        itemIdx: itemIdx,
                        systemImage: "cube.transparent",
                        title: TroveL10n.t("inspector.spatial3d.open_stage", fallback: "在 3D / 材质舞台中检视")
                    ) { appState.openLightbox(itemIdx: itemIdx) }
                    .equatable()
                }
            }
        }
    }

}

struct InspectorCreativeToolsSection: View {
    let appState: AppState
    let itemIdx: UInt32
    let itemId: String
    let normExt: String
    let originalPath: String?
    let domainMeta: AssetDomainMetaRecord?
    let traits: AssetTraits
    let animationsEnabled: Bool
    var isInLightboxStage: Bool = false

    @ViewState private var lutSizeText: String? = nil
    @ViewState private var modelInfo: AIModelHeaderSummary? = nil

    var body: some View {
        InspectorDisclosureSection(
            TroveL10n.t("inspector.tools.title", fallback: "创作工具、LUT 与 AI 模型"),
            animationsEnabled: animationsEnabled
        ) {
            if let arch = modelInfo?.architecture ?? domainMeta?.aigcArch {
                Text(arch)
                    .font(.caption2.monospaced().weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(TroveGlassTokens.recessedWellFill, in: Capsule())
            }
        } content: {
            VStack(alignment: .leading, spacing: 6) {
                if let lutSz = lutSizeText {
                    InspectorDomainKVRow(TroveL10n.t("inspector.tools.lut_spec", fallback: "3D LUT 规格"), lutSz)
                }
                if let arch = modelInfo?.architecture ?? domainMeta?.aigcArch {
                    InspectorDomainKVRow(TroveL10n.t("inspector.tools.aigc_arch", fallback: "基模架构"), arch)
                }
                if let prec = modelInfo?.precisionSummary {
                    InspectorDomainKVRow(TroveL10n.t("inspector.tools.precision", fallback: "权重精度"), prec)
                }
                if let triggers = modelInfo?.triggerWords, !triggers.isEmpty {
                    FlowLayout(spacing: 4, lineSpacing: 4) {
                        ForEach(triggers.prefix(6), id: \.self) { tw in
                            InspectorDomainChip(tw)
                        }
                    }
                }
                FlowLayout(spacing: 4, lineSpacing: 4) {
                    if traits.contains(.lut3D) || ["cube", "3dl", "look"].contains(normExt) {
                        InspectorDomainChip("3D LUT")
                    }
                    if traits.contains(.shaderLive) || ["glsl", "frag", "wgsl", "metal", "hlsl"].contains(normExt) {
                        InspectorDomainChip("Shader")
                    }
                    if traits.contains(.brushPack) || ["abr", "brush", "brushset", "sut"].contains(normExt) {
                        InspectorDomainChip(TroveL10n.t("inspector.tools.brush_pack", fallback: "笔刷库"))
                    }
                    if traits.contains(.workflowGraph) {
                        InspectorDomainChip("ComfyUI")
                    }
                }
                if !isInLightboxStage && appState.lightboxItemIdx != itemIdx {
                    InspectorStageOpenButton(
                        itemIdx: itemIdx,
                        systemImage: "wand.and.stars",
                        title: TroveL10n.t("inspector.tools.open_stage", fallback: "打开创作工具舞台")
                    ) { appState.openLightbox(itemIdx: itemIdx) }
                    .equatable()
                }
            }
        }
        .task(id: itemId) {
            lutSizeText = nil
            modelInfo = nil
            guard let path = originalPath, !path.isEmpty, !ICloudPlatformService.isDataless(path: path) else { return }
            let ext = normExt
            let fallbackArch = domainMeta?.aigcArch
            if ["cube", "3dl", "look"].contains(ext) {
                let sz = await Task.detached(priority: .utility) { () -> String? in
                    guard let asset = try? LUT3DLoader.load(fromFileURL: URL(fileURLWithPath: path)) else { return nil }
                    return "\(asset.size)×\(asset.size)×\(asset.size) (\(asset.title))"
                }.value
                if !Task.isCancelled { lutSizeText = sz }
            } else if ["safetensors", "gguf", "onnx", "ckpt", "pt", "pth"].contains(ext) {
                let info = await Task.detached(priority: .utility) {
                    AIModelHeaderSummary.inspect(url: URL(fileURLWithPath: path), ext: ext, fallbackArch: fallbackArch)
                }.value
                if !Task.isCancelled { modelInfo = info }
            }
        }
    }

}

struct InspectorTextDocAndLinksSection: View {
    let appState: AppState
    let itemIdx: UInt32
    let itemId: String
    let domainMeta: AssetDomainMetaRecord?
    let payload: AssetPayloadRecord?
    let links: [AssetLinkRecord]
    let traits: AssetTraits
    let animationsEnabled: Bool

    private static func localizedLinkKindLabel(_ raw: String) -> String {
        switch raw.lowercased() {
        case "related":
            return TroveL10n.t("inspector.v095.lineage.kind_related", fallback: "相关联")
        case "book_excerpt":
            return TroveL10n.t("inspector.v095.lineage.kind_excerpt", fallback: "书页摘录")
        case "derived", "derived_from", "generated_from":
            return TroveL10n.t("inspector.v095.lineage.kind_derived", fallback: "衍生")
        case "lut_ref", "uses_lut":
            return TroveL10n.t("inspector.v095.lineage.kind_lut", fallback: "LUT 参考")
        case "reference", "ref":
            return TroveL10n.t("inspector.v095.lineage.kind_ref", fallback: "参考")
        default:
            return raw
        }
    }

    var body: some View {
        let promptVars = payload?.promptVariables ?? []
        let hasDocOrCode = (domainMeta?.codeLang?.isEmpty == false)
            || ((domainMeta?.pageCount ?? 0) > 0)
            || !promptVars.isEmpty

        if hasDocOrCode {
            InspectorDisclosureSection(
                TroveL10n.t("inspector.textdoc.section_title", fallback: "文档与代码"),
                animationsEnabled: animationsEnabled,
                storageKey: "text_doc"
            ) {
                VStack(alignment: .leading, spacing: 6) {
                    if let lang = domainMeta?.codeLang, !lang.isEmpty {
                        InspectorDomainKVRow(TroveL10n.t("inspector.textdoc.code_lang", fallback: "代码语言"), lang.uppercased())
                    }
                    if let pages = domainMeta?.pageCount, pages > 0 {
                        InspectorDomainKVRow(TroveL10n.t("inspector.textdoc.page_count", fallback: "页数"), "\(pages)")
                    }
                    if !promptVars.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(TroveL10n.t("inspector.textdoc.prompt_vars", fallback: "Prompt 变量槽位"))
                                .font(.caption2).foregroundStyle(.secondary)
                            FlowLayout(spacing: 4, lineSpacing: 4) {
                                ForEach(promptVars, id: \.self) { v in
                                    InspectorDomainChip("{{\(v)}}", monospaced: true)
                                }
                            }
                        }
                    }
                }
            }
        }
    }

}

struct InspectorWebArchiveSection: View {
    let appState: AppState
    let itemIdx: UInt32
    let itemId: String
    let normExt: String
    let detail: [String: Any]
    let domainMeta: AssetDomainMetaRecord?
    let traits: AssetTraits
    let animationsEnabled: Bool
    var isInLightboxStage: Bool = false

    @ViewState private var fetchedEntryCount: Int? = nil

    private var effectiveEntryCount: Int? {
        if let fc = domainMeta?.fileCount, fc > 0 { return fc }
        if let ec = domainMeta?.entryCount, ec > 0 { return ec }
        return fetchedEntryCount
    }

    private var topExtSummary: [(ext: String, count: Int)] {
        guard let map = domainMeta?.extCounts, !map.isEmpty else { return [] }
        return map.sorted { a, b in
            if a.value != b.value { return a.value > b.value }
            return a.key < b.key
        }.prefix(5).map { (ext: $0.key, count: $0.value) }
    }

    private var sourceHost: String? {
        guard let raw = detail["url"] as? String,
              let host = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines))?.host,
              !host.isEmpty
        else { return nil }
        return host
    }

    var body: some View {
        let countDisplay = effectiveEntryCount
        InspectorDisclosureSection(
            TroveL10n.t("inspector.webarchive.title", fallback: "网页、引用与归档属性"),
            animationsEnabled: animationsEnabled
        ) {
            if let cnt = countDisplay, cnt > 0 {
                Text("\(cnt)")
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(TroveGlassTokens.recessedWellFill, in: Capsule())
            }
        } content: {
            VStack(alignment: .leading, spacing: 6) {
                if let host = sourceHost {
                    InspectorDomainKVRow(TroveL10n.t("inspector.webarchive.source_site", fallback: "来源域名"), host)
                }
                if let cnt = countDisplay, cnt > 0 {
                    InspectorDomainKVRow(TroveL10n.t("inspector.webarchive.entry_count", fallback: "归档内文件数"), "\(cnt)", selectable: false)
                }
                if !topExtSummary.isEmpty {
                    FlowLayout(spacing: 4, lineSpacing: 4) {
                        ForEach(topExtSummary, id: \.ext) { item in
                            Text("\(item.ext.uppercased()) ×\(item.count)")
                                .font(.caption2.monospaced().weight(.medium))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(TroveGlassTokens.controlSurfaceFill, in: Capsule())
                        }
                    }
                }
                FlowLayout(spacing: 4, lineSpacing: 4) {
                    if traits.contains(.sandboxActive) || normExt == "html" || normExt == "webarchive" || normExt == "mhtml" {
                        InspectorDomainChip(TroveL10n.t("inspector.webarchive.sandbox", fallback: "禁网沙箱"))
                    }
                    if traits.contains(.archiveInspectable) || ["zip", "eaglepack", "trovepack"].contains(normExt) {
                        InspectorDomainChip(TroveL10n.t("inspector.webarchive.archive", fallback: "可透视归档"))
                    }
                    if traits.contains(.webBookmark) || normExt == "url" || normExt == "webloc" {
                        InspectorDomainChip(TroveL10n.t("virtual.kind.bookmark", fallback: "网页书签"))
                    }
                }
                InspectorStageOpenButton(
                    itemIdx: itemIdx,
                    systemImage: "doc.zipper",
                    title: TroveL10n.t("inspector.webarchive.open_stage", fallback: "打开归档透视 / 沙箱预览")
                ) { appState.openLightbox(itemIdx: itemIdx) }
                .equatable()
            }
        }
        .task(id: itemId) {
            fetchedEntryCount = nil
            if let existing = domainMeta?.fileCount ?? domainMeta?.entryCount, existing > 0 {
                return
            }
            guard !itemId.isEmpty, let lib = appState.libHandle,
                  traits.contains(.archiveInspectable) || ["zip", "7z", "rar", "eaglepack", "trovepack"].contains(normExt)
            else { return }
            let iid = itemId
            let count = await Task.detached(priority: .utility) { () -> Int? in
                guard let wf = lib.workflowGet(section: "archive_entries:\(iid)") else { return nil }
                let dataDict = (wf["data"] as? [String: Any]) ?? wf
                if let fc = (dataDict["fileCount"] as? NSNumber)?.intValue, fc > 0 { return fc }
                if let ec = (dataDict["entryCount"] as? NSNumber)?.intValue, ec > 0 { return ec }
                if let arr = (dataDict["entries"] as? [Any]) ?? (wf["entries"] as? [Any]) {
                    return arr.count
                }
                return nil
            }.value
            if !Task.isCancelled { fetchedEntryCount = count }
        }
    }
}

// MARK: - v0.9.5 Sparse RAM Card Meta Slab Highlights (#78 bits 7..=10)

struct InspectorExtendedMetaHighlightsSection: View {
    let appState: AppState
    let extendedMeta: WallCardExtendedMeta
    let animationsEnabled: Bool

    private var hasQualityOrAI: Bool {
        extendedMeta.quality != nil || extendedMeta.aiEnrichment != nil
    }

    var body: some View {
        if hasQualityOrAI {
            InspectorDisclosureSection(
                TroveL10n.t("inspector.v095.extmeta.title", fallback: "画质评估与 VLM 语义"),
                animationsEnabled: animationsEnabled
            ) {
                if let ae = extendedMeta.quality?.aestheticScore {
                    Text(String(format: "%.2f", ae))
                        .font(.caption2.monospaced().weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(TroveGlassTokens.recessedWellFill, in: Capsule())
                }
            } content: {
                VStack(alignment: .leading, spacing: 8) {
                    if let q = extendedMeta.quality {
                        FlowLayout(spacing: 4, lineSpacing: 4) {
                            if let ae = q.aestheticScore {
                                InspectorDomainChip(
                                    TroveL10n.f("inspector.v095.qual.aesthetic_fmt", fallback: "美学 %.2f", ae)
                                )
                            }
                            if let sh = q.sharpScore {
                                InspectorDomainChip(
                                    TroveL10n.f("inspector.v095.qual.sharp_fmt", fallback: "锐度 %.2f", sh)
                                )
                            }
                            if let bl = q.blurScore {
                                InspectorDomainChip(
                                    TroveL10n.f("inspector.v095.qual.blur_fmt", fallback: "模糊 %.2f", bl),
                                    tint: bl >= 0.45 ? .orange : .secondary,
                                    semanticAccent: bl >= 0.45
                                )
                            }
                            if q.eyesClosed == true {
                                InspectorDomainChip(
                                    TroveL10n.t("inspector.v095.qual.eyes_closed", fallback: "检测到闭眼"),
                                    tint: .orange,
                                    semanticAccent: true
                                )
                            }
                            if q.isUtility == true {
                                InspectorDomainChip(
                                    TroveL10n.t("inspector.v095.qual.utility", fallback: "功能杂图"),
                                    tint: .orange,
                                    semanticAccent: true
                                )
                            }
                        }
                    }

                    if let ai = extendedMeta.aiEnrichment {
                        if let cap = ai.caption, !cap.isEmpty {
                            Text(cap)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }

                        FlowLayout(spacing: 4, lineSpacing: 4) {
                            if let st = ai.style, !st.isEmpty {
                                clickableVLMChip(prefix: "style", label: TroveL10n.f("inspector.v095.vlm.style_fmt", fallback: "风格：%@", st), value: st, tint: .accentColor)
                            }
                            if let lt = ai.lighting, !lt.isEmpty {
                                clickableVLMChip(prefix: "lighting", label: TroveL10n.f("inspector.v095.vlm.lighting_fmt", fallback: "布光：%@", lt), value: lt, tint: .accentColor)
                            }
                            if let md = ai.mood, !md.isEmpty {
                                clickableVLMChip(prefix: "mood", label: TroveL10n.f("inspector.v095.vlm.mood_fmt", fallback: "情绪：%@", md), value: md, tint: .accentColor)
                            }
                        }
                    }
                }
            }
        }
    }

    private func clickableVLMChip(prefix: String, label: String, value: String, tint: Color) -> some View {
        let formattedValue = value.contains(where: \.isWhitespace) ? "\"\(value)\"" : value
        let token = "\(prefix):\(formattedValue)"
        return Button {
            if appState.isSemanticInputActive {
                appState.exitSemanticSearch()
            }
            appState.searchDSL.searchText = AppState.applyingDSLToken(token, to: appState.searchDSL.searchText, replacingTrailingPartial: false)
            appState.runQueryAndLayout()
            appState.recordNavigationStateSnapshot(captureScrollAnchor: true)
        } label: {
            InspectorDomainChip(label, tint: tint, semanticAccent: true)
        }
        .buttonStyle(.plain)
        .help(TroveL10n.f("inspector.v095.vlm.filter_help", fallback: "点按筛选 %@", token))
        .accessibilityLabel(TroveL10n.f("inspector.v095.vlm.filter_help", fallback: "点按筛选 %@", token))
    }
}

