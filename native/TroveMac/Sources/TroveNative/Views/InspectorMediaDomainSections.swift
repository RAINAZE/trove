import AppKit
import SwiftUI

// MARK: - Shared Equatable Domain Inspector Primitives

struct InspectorDomainKVRow: View, Equatable {
    let key: String
    let value: String
    var monospacedDigits: Bool = true
    var selectable: Bool = true

    init(_ key: String, _ value: String, monospacedDigits: Bool = true, selectable: Bool = true) {
        self.key = key
        self.value = value
        self.monospacedDigits = monospacedDigits
        self.selectable = selectable
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(key)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Spacer(minLength: 4)
            valueText
        }
    }

    @ViewBuilder
    private var valueText: some View {
        let base = Text(value)
            .font(monospacedDigits ? .caption2.monospacedDigit().weight(.medium) : .caption2.weight(.medium))
            .foregroundStyle(.primary)
            .lineLimit(1)
            .truncationMode(.middle)
        if selectable {
            base.textSelection(.enabled)
        } else {
            base
        }
    }
}

struct InspectorDomainChip: View, Equatable {
    let text: String
    let tint: Color
    var monospaced: Bool = false
    var semanticAccent: Bool = false

    init(_ text: String, tint: Color = .secondary, monospaced: Bool = false, semanticAccent: Bool = false) {
        self.text = text
        self.tint = tint
        self.monospaced = monospaced
        self.semanticAccent = semanticAccent
    }

    var body: some View {
        Text(text)
            .font(monospaced ? .caption2.monospaced().weight(.medium) : .caption2.weight(.medium))
            .foregroundStyle(semanticAccent ? tint : Color.secondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 2)
            .background(semanticAccent ? tint.opacity(0.14) : TroveGlassTokens.recessedWellFill, in: Capsule())
    }
}

struct InspectorStageOpenButton: View, Equatable {
    let itemIdx: UInt32
    let systemImage: String
    let title: String
    let action: () -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.itemIdx == rhs.itemIdx
            && lhs.systemImage == rhs.systemImage
            && lhs.title == rhs.title
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: systemImage)
                    .font(.system(size: 11))
                Text(title)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5.5)
            .background(TroveGlassTokens.controlSurfaceFill, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Phase 1 Domain Outbound Actions Bar & Font / Design Source Inspector Sections

struct InspectorPhase1OutboundBar: View {
    let appState: AppState
    @ObservedObject private var fontActivation = FontActivationService.shared

    let itemIdx: UInt32
    let itemId: String
    let itemName: String
    let normExt: String
    let domain: AssetDomain
    let compoundKind: CompoundKind
    let members: [AssetMemberRecord]
    let domainMeta: AssetDomainMetaRecord?
    let originalPath: String?

    private var isSVG: Bool {
        normExt == "svg" && !(originalPath ?? "").isEmpty
    }

    private var isFont: Bool {
        domain == .typography || AssetTaxonomy.fontExts.contains(normExt) || compoundKind == .fontFamily
    }

    private var isRAWCompanion: Bool {
        compoundKind == .rawJpgPair
    }

    private var fontURLs: [URL] {
        var urls: [URL] = []
        var seen = Set<String>()
        if let p = originalPath, !p.isEmpty, seen.insert(p).inserted {
            urls.append(URL(fileURLWithPath: p))
        }
        for m in members {
            if let p = m.resolvedPath, !p.isEmpty, seen.insert(p).inserted {
                urls.append(URL(fileURLWithPath: p))
            }
        }
        return urls
    }

    private var canActivateFont: Bool {
        fontURLs.contains { FontActivationService.isActivatableExtension($0.pathExtension) }
    }

    private var isFontActivated: Bool {
        !itemId.isEmpty && fontActivation.isActivated(assetId: itemId)
    }

    var body: some View {
        if isSVG || isFont || isRAWCompanion {
            TroveGlassDivider()

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.up.right.square")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Text(TroveL10n.t("inspector.outbound.title", fallback: "快捷消费出口"))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                }

                if isSVG, let svgPath = originalPath {
                    HStack(spacing: 5) {
                        svgActionButton(title: "SVG", path: svgPath, format: .svg)
                        svgActionButton(title: "React", path: svgPath, format: .reactJSX())
                        svgActionButton(title: "SwiftUI", path: svgPath, format: .swiftUI())
                        svgActionButton(title: "PNG", path: svgPath, format: .crispPNG(targetPixelSize: 1024))
                    }
                }

                if isFont {
                    HStack(spacing: 6) {
                        Button {
                            toggleFontActivation()
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: isFontActivated ? "checkmark.circle.fill" : "bolt.circle")
                                    .font(.system(size: 11, weight: .semibold))
                                Text(
                                    isFontActivated
                                        ? TroveL10n.t("font.action.deactivate_temp", fallback: "已临时激活")
                                        : TroveL10n.t("font.action.activate_temp", fallback: "一键临时激活")
                                )
                                .font(.caption.weight(.semibold))
                                .lineLimit(1)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 5)
                            .foregroundStyle(isFontActivated ? .white : (canActivateFont ? Color.primary : Color.secondary))
                            .background(
                                isFontActivated ? Color.green.opacity(0.84) : TroveGlassTokens.controlSurfaceFill,
                                in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                            )
                        }
                        .buttonStyle(.plain)
                        .disabled(!canActivateFont && !isFontActivated)
                        .help(
                            canActivateFont
                                ? TroveL10n.t("font.action.activate_tooltip", fallback: "零拷贝在 macOS 当前会话临时注册，退出 Trove 自动卸载")
                                : TroveL10n.t("font.error.web_font_unsupported", fallback: "Web 字体（WOFF/WOFF2）仅支持试字预览，不支持系统会话激活")
                        )

                        Button {
                            copyFontFaceCSS()
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "doc.on.doc")
                                    .font(.system(size: 10.5))
                                Text("@font-face")
                                    .font(.caption.weight(.medium))
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(TroveGlassTokens.controlSurfaceFill, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }

                if isRAWCompanion {
                    InspectorStageOpenButton(
                        itemIdx: itemIdx,
                        systemImage: "rectangle.lefthalf.inset.filled.arrow.left",
                        title: TroveL10n.t("inspector.outbound.raw_compare", fallback: "在灯箱中对照 RAW 与伴生 JPG")
                    ) { appState.openLightbox(itemIdx: itemIdx) }
                    .equatable()
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private func svgActionButton(title: String, path: String, format: SVGOutboundFormat) -> some View {
        Button {
            let ok = SVGOutboundExporter.copyToPasteboard(fromPath: path, format: format, recolor: .original)
            if ok {
                appState.showToast(TroveL10n.f("stage.2d.svg_copied_fmt", fallback: "已复制 %@ 到剪贴板", title), severity: .success)
            } else {
                appState.showToast(TroveL10n.t("stage.2d.svg_copy_failed", fallback: "SVG 导出失败（文件可能已损坏或含不安全节点）"), severity: .warning)
            }
        } label: {
            Text(title)
                .font(.system(size: 10.5, weight: .semibold))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 5)
                .background(TroveGlassTokens.controlSurfaceFill, in: RoundedRectangle(cornerRadius: 6.5, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private func toggleFontActivation() {
        guard !itemId.isEmpty else { return }
        if isFontActivated {
            let count = fontActivation.deactivate(assetId: itemId)
            appState.showToast(TroveL10n.f("font.toast.deactivated", fallback: "已卸载临时字体（%d 个文件）", count), severity: .info)
        } else {
            switch fontActivation.activate(fontURLs: fontURLs, assetId: itemId) {
            case .success(let count):
                appState.showToast(TroveL10n.f("font.toast.activated", fallback: "已临时激活 %d 个字体文件（退出 Trove 自动清理）", count), severity: .success)
            case .failure(let err):
                appState.showToast(err.localizedDescription, severity: .warning)
            }
        }
    }

    private func copyFontFaceCSS() {
        let family = domainMeta?.fontFamily ?? (itemName.isEmpty ? "TroveFont" : itemName)
        let fileName = originalPath.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "\(family).\(normExt.isEmpty ? "ttf" : normExt)"
        let fmt: String
        switch normExt {
        case "otf": fmt = "opentype"
        case "woff2": fmt = "woff2"
        case "woff": fmt = "woff"
        default: fmt = "truetype"
        }
        let css = """
        @font-face {
          font-family: '\(family)';
          src: url('./\(fileName)') format('\(fmt)');
          font-display: swap;
        }
        """
        TrovePasteboard.copy(css)
        appState.showToast(TroveL10n.t("stage.toast.copied", fallback: "已复制到剪贴板"), severity: .success)
    }
}

struct InspectorFontMetadataSection: View {
    @ObservedObject private var fontActivation = FontActivationService.shared
    let itemId: String
    let originalPath: String?
    let domainMeta: AssetDomainMetaRecord?
    let traits: AssetTraits
    let memberCount: Int
    let animationsEnabled: Bool

    @ViewState private var probedFace: FontFaceDescriptorInfo? = nil
    @ViewState private var probedFaceCount: Int = 0

    private var cjkTags: [String] {
        let mask = domainMeta?.fontCjkMask ?? 0
        var out: [String] = []
        if (mask & (1 << 0)) != 0 { out.append("SC") }
        if (mask & (1 << 1)) != 0 { out.append("TC") }
        if (mask & (1 << 2)) != 0 { out.append("JP") }
        if (mask & (1 << 3)) != 0 { out.append("KR") }
        if out.isEmpty && traits.contains(.fontCjk) { out.append("CJK") }
        return out
    }

    var body: some View {
        let urls: [URL] = (originalPath.flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }).map { [$0] } ?? []
        let actState = itemId.isEmpty ? FontActivationState.inactive : fontActivation.activationState(assetId: itemId, fontURLs: urls)
        let famDisplay = domainMeta?.fontFamily ?? probedFace?.familyName
        let subDisplay = domainMeta?.fontSubfamily ?? probedFace?.styleName
        let isVariable = traits.contains(.variableFont) || !(probedFace?.variationAxes.isEmpty ?? true) || !(domainMeta?.fontAxes.isEmpty ?? true)

        InspectorDisclosureSection(
            TroveL10n.t("inspector.font.title", fallback: "字体与排版属性"),
            animationsEnabled: animationsEnabled
        ) {
            if actState == .sessionActive {
                Text(TroveL10n.t("inspector.font.active_badge", fallback: "会话已激活"))
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.green)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.green.opacity(0.14), in: Capsule())
            } else if actState == .systemInstalled {
                Text(TroveL10n.t("font.badge.system_installed", fallback: "系统已安装"))
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(TroveGlassTokens.recessedWellFill, in: Capsule())
            }
        } content: {
            VStack(alignment: .leading, spacing: 6) {
                if let fam = famDisplay, !fam.isEmpty {
                    InspectorDomainKVRow(TroveL10n.t("inspector.font.family", fallback: "字族"), fam)
                }
                if let sub = subDisplay, !sub.isEmpty {
                    InspectorDomainKVRow(TroveL10n.t("inspector.font.subfamily", fallback: "字重样式"), sub)
                }
                if let ps = probedFace?.postScriptName, !ps.isEmpty {
                    InspectorDomainKVRow("PostScript", ps)
                }
                if let cls = domainMeta?.fontStyleCls {
                    InspectorDomainKVRow(TroveL10n.t("inspector.font.style_class", fallback: "风格分类"), cls)
                }
                if let lic = domainMeta?.fontLicense {
                    InspectorDomainKVRow(TroveL10n.t("inspector.font.license", fallback: "授权协议"), lic)
                }
                if let face = probedFace, face.glyphCount > 0 {
                    InspectorDomainKVRow(
                        TroveL10n.t("inspector.font.glyphs_upm", fallback: "字形 / UPM"),
                        "\(face.glyphCount) · \(face.unitsPerEm)"
                    )
                }
                let effectiveStyles = max(memberCount, probedFaceCount)
                if effectiveStyles > 1 {
                    InspectorDomainKVRow(TroveL10n.t("inspector.font.styles_count", fallback: "家族成员"), "\(effectiveStyles)")
                }

                FlowLayout(spacing: 4, lineSpacing: 4) {
                    if isVariable {
                        InspectorDomainChip(TroveL10n.t("font.badge.variable", fallback: "可变字体"))
                    }
                    if let axes = probedFace?.variationAxes, !axes.isEmpty {
                        ForEach(axes.prefix(4)) { axis in
                            InspectorDomainChip(axis.name)
                        }
                    } else if let axes = domainMeta?.fontAxes, !axes.isEmpty {
                        ForEach(axes.prefix(4), id: \.self) { axis in
                            InspectorDomainChip(axis)
                        }
                    }
                    if traits.contains(.fontCommercialOk) {
                        InspectorDomainChip(TroveL10n.t("font.badge.commercial_ok", fallback: "可商用"), tint: .green, semanticAccent: true)
                    }
                    ForEach(cjkTags, id: \.self) { tag in
                        InspectorDomainChip(tag)
                    }
                }
            }
        }
        .task(id: itemId) {
            probedFace = nil
            probedFaceCount = 0
            guard let path = originalPath, !path.isEmpty,
                  !ICloudPlatformService.isDataless(path: path)
            else { return }
            let url = URL(fileURLWithPath: path)
            let result = await Task.detached(priority: .utility) { () -> (FontFaceDescriptorInfo?, Int) in
                guard let info = LightboxFontInspector.inspect(url: url, maxFaces: 16) else { return (nil, 0) }
                return (info.faces.first, info.faces.count)
            }.value
            if !Task.isCancelled {
                probedFace = result.0
                probedFaceCount = result.1
            }
        }
    }

}

struct InspectorDesignSourceSection: View {
    let appState: AppState
    let itemIdx: UInt32
    let itemId: String
    let normExt: String
    let originalPath: String?
    let domainMeta: AssetDomainMetaRecord?
    let traits: AssetTraits
    let animationsEnabled: Bool
    var isInLightboxStage: Bool = false

    @ViewState private var artboardCount: Int = 0
    @ViewState private var isExtractingArtboards: Bool = false

    var body: some View {
        InspectorDisclosureSection(
            TroveL10n.t("inspector.design.title", fallback: "平面与设计源文件属性"),
            animationsEnabled: animationsEnabled
        ) {
            if isExtractingArtboards {
                ProgressView()
                    .controlSize(.mini)
            } else if artboardCount > 0 {
                Text(TroveL10n.f("stage.2d.artboards_count", fallback: "画板 (%d)", artboardCount))
                    .font(.system(size: 9.5, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(TroveGlassTokens.controlSurfaceFill, in: Capsule())
            }
        } content: {
            VStack(alignment: .leading, spacing: 7) {
                if let layers = domainMeta?.psdLayerCount, layers > 0 {
                    InspectorDomainKVRow(TroveL10n.t("inspector.design.psd_layers", fallback: "图层数"), "\(layers)")
                }
                if let cm = domainMeta?.psdColorMode, !cm.isEmpty {
                    InspectorDomainKVRow(TroveL10n.t("inspector.design.color_mode", fallback: "色彩模式"), cm)
                }
                if let exrCh = domainMeta?.exrChannels, !exrCh.isEmpty {
                    InspectorDomainKVRow(TroveL10n.t("inspector.design.exr_channels", fallback: "EXR 通道"), exrCh.prefix(6).joined(separator: ", "))
                }

                FlowLayout(spacing: 4, lineSpacing: 4) {
                    if traits.contains(.cmykPrint) {
                        InspectorDomainChip("CMYK")
                    }
                    if traits.contains(.multiArtboard) || artboardCount > 1 {
                        InspectorDomainChip(TroveL10n.t("inspector.design.multi_artboard", fallback: "多画板"))
                    }
                    if traits.contains(.pixelArt) {
                        InspectorDomainChip(TroveL10n.t("stage.2d.pixel_nearest", fallback: "像素最近邻"))
                    }
                    if traits.contains(.tileable) {
                        InspectorDomainChip(TroveL10n.t("stage.2d.tile_3x3", fallback: "无缝贴图"))
                    }
                    if AssetTaxonomy.designExts.contains(normExt) {
                        InspectorDomainChip(normExt.uppercased(), monospaced: true)
                    }
                }

                if artboardCount > 0 {
                    InspectorStageOpenButton(
                        itemIdx: itemIdx,
                        systemImage: "rectangle.on.rectangle.angled",
                        title: TroveL10n.t("inspector.design.open_artboards", fallback: "在灯箱中浏览全部画板")
                    ) { appState.openLightbox(itemIdx: itemIdx) }
                    .equatable()
                }
            }
        }
        .task(id: itemId) {
            guard !itemId.isEmpty else {
                artboardCount = 0
                isExtractingArtboards = false
                return
            }
            let iid = itemId
            let srcPath = originalPath
            let ext = normExt
            let canExtract = ["ai", "sketch", "fig", "procreate", "xd", "kra", "psd", "psb"].contains(ext)
            isExtractingArtboards = canExtract
            let count = await Task.detached(priority: .utility) { () -> Int in
                if canExtract {
                    return DesignArtboardStore.ensureArtboardsExtracted(forItemId: iid, sourcePath: srcPath).count
                }
                return DesignArtboardStore.loadArtboards(forItemId: iid).count
            }.value
            if !Task.isCancelled {
                artboardCount = count
                isExtractingArtboards = false
            }
        }
    }

}

// MARK: - Phase 2 D3 Audio & D2 Motion Inspector Sections

struct InspectorAudioMetadataSection: View {
    let appState: AppState
    @ObservedObject private var audioEngine = AmbientAudioEngine.shared

    let itemIdx: UInt32
    let itemId: String
    let itemName: String
    let originalPath: String?
    let compoundKind: CompoundKind
    let members: [AssetMemberRecord]
    let domainMeta: AssetDomainMetaRecord?
    let traits: AssetTraits
    let animationsEnabled: Bool
    var isInLightboxStage: Bool = false

    private var stemTracks: [AudioStemTrack] {
        guard compoundKind == .audioStems
            || members.contains(where: { $0.role.lowercased().contains("stem") })
        else { return [] }
        var out: [AudioStemTrack] = []
        var seen = Set<String>()
        for m in members {
            guard let p = m.resolvedPath, !p.isEmpty, seen.insert(p).inserted else { continue }
            out.append(AudioStemTrack(id: m.id, label: m.subLabel.isEmpty ? m.displayFileName : m.subLabel, path: p, isMuted: false, isSolo: false))
        }
        if !out.isEmpty, let primary = originalPath, !primary.isEmpty, seen.insert(primary).inserted {
            out.insert(
                AudioStemTrack(
                    id: "primary_\(itemId)",
                    label: URL(fileURLWithPath: primary).deletingPathExtension().lastPathComponent,
                    path: primary,
                    isMuted: false,
                    isSolo: false
                ),
                at: 0
            )
        }
        return out
    }

    private var isCurrentlyAuditioning: Bool {
        !itemId.isEmpty && audioEngine.currentAssetId == itemId
    }

    var body: some View {
        InspectorDisclosureSection(
            TroveL10n.t("inspector.audio.title", fallback: "音频与声学属性"),
            animationsEnabled: animationsEnabled
        ) {
            if let key = domainMeta?.audioKey, !key.isEmpty {
                Text(key)
                    .font(.caption2.monospaced().weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(TroveGlassTokens.recessedWellFill, in: Capsule())
            }
        } content: {
            VStack(alignment: .leading, spacing: 6) {
                if let ucs = domainMeta?.audioUcsCat, !ucs.isEmpty {
                    InspectorDomainKVRow(TroveL10n.t("inspector.audio.ucs", fallback: "UCS 分类"), ucs)
                }
                if let bpm = domainMeta?.audioBpm, bpm > 0 {
                    InspectorDomainKVRow("BPM", String(format: "%.1f", bpm))
                }
                if let key = domainMeta?.audioKey, !key.isEmpty {
                    InspectorDomainKVRow(TroveL10n.t("inspector.audio.key", fallback: "Camelot 调性"), key)
                }
                if let lufs = domainMeta?.audioLufs {
                    InspectorDomainKVRow("LUFS", String(format: "%.1f LUFS", lufs))
                }
                if compoundKind == .audioStems || !stemTracks.isEmpty {
                    let count = max(stemTracks.count, members.count)
                    InspectorDomainKVRow(TroveL10n.t("inspector.audio.stems", fallback: "多轨 Stem"), TroveL10n.f("audio.dock.stems_badge", fallback: "%d 轨", count))
                }

                FlowLayout(spacing: 4, lineSpacing: 4) {
                    if compoundKind == .audioStems || traits.contains(.audioStems) {
                        InspectorDomainChip("STEM", monospaced: true)
                    }
                    if traits.contains(.seamlessLoop) {
                        InspectorDomainChip(TroveL10n.t("inspector.audio.loop", fallback: "无缝循环"))
                    }
                    if traits.contains(.hasTranscript) {
                        InspectorDomainChip(TroveL10n.t("inspector.audio.transcript", fallback: "已转写"))
                    }
                    if traits.contains(.hasBpmKey) {
                        InspectorDomainChip("BPM / Key")
                    }
                }

                if let path = originalPath, !path.isEmpty {
                    HStack(spacing: 6) {
                        Button {
                            if isCurrentlyAuditioning {
                                audioEngine.togglePlayPause()
                            } else if ICloudPlatformService.isDataless(path: path) {
                                appState.showToast(
                                    TroveL10n.t("icloud.dataless.stub_notice", fallback: "此音频文件目前仅存储在 iCloud 云端，请先下载原文件后再试听"),
                                    severity: .info
                                )
                            } else {
                                audioEngine.play(
                                    assetId: itemId.isEmpty ? path : itemId,
                                    title: itemName,
                                    path: path,
                                    stems: stemTracks
                                )
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: (isCurrentlyAuditioning && audioEngine.isPlaying) ? "pause.fill" : "play.fill")
                                    .font(.system(size: 10.5, weight: .semibold))
                                Text(
                                    (isCurrentlyAuditioning && audioEngine.isPlaying)
                                        ? TroveL10n.t("audio.dock.pause", fallback: "暂停试听")
                                        : TroveL10n.t("inspector.audio.audition", fallback: "底部试听")
                                )
                                .font(.caption.weight(.semibold))
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 5)
                            .foregroundStyle(isCurrentlyAuditioning ? .white : .primary)
                            .background(
                                isCurrentlyAuditioning ? Color.accentColor : TroveGlassTokens.controlSurfaceFill,
                                in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                            )
                        }
                        .buttonStyle(.plain)

                        if !isInLightboxStage && appState.lightboxItemIdx != itemIdx {
                            Button {
                                appState.openLightbox(itemIdx: itemIdx)
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "waveform")
                                        .font(.system(size: 10.5))
                                    Text(TroveL10n.t("inspector.audio.open_studio", fallback: "声音舞台"))
                                        .font(.caption.weight(.medium))
                                }
                                .padding(.horizontal, 9)
                                .padding(.vertical, 5)
                                .background(TroveGlassTokens.controlSurfaceFill, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.top, 2)
                }
            }
        }
    }

}

struct InspectorMotionMetadataSection: View {
    @ObservedObject var appState: AppState

    let itemIdx: UInt32
    let itemId: String
    let normExt: String
    let originalPath: String?
    let detail: [String: Any]
    let domainMeta: AssetDomainMetaRecord?
    let compoundKind: CompoundKind
    let members: [AssetMemberRecord]
    let traits: AssetTraits
    let animationsEnabled: Bool
    var isInLightboxStage: Bool = false

    @ViewState private var probedFPS: Double? = nil
    @ViewState private var probedLottieLayers: Int? = nil
    @ViewState private var shotMarkers: [LightboxVideoBookmark] = []
    @ViewState private var watchResetTick: UInt64 = 0

    private var watchFootprint: (playCount: Int, lastViewedAtMs: Int64, watchSeconds: Int) {
        let _ = watchResetTick
        let detPc = (detail["playCount"] as? NSNumber)?.intValue ?? 0
        let detLv = (detail["lastViewedAtMs"] as? NSNumber)?.int64Value ?? 0
        let detWs = (detail["watchSeconds"] as? NSNumber)?.intValue ?? 0
        if let live = VideoWatchTracker.shared.stat(for: itemId) {
            return (
                max(detPc, live.playCount),
                max(detLv, live.lastViewedAtMs),
                max(detWs, live.watchSeconds)
            )
        }
        return (detPc, detLv, detWs)
    }

    private var nfoMeta: VideoNfoMeta? {
        VideoNfoMeta.parse(from: detail)
    }

    private var metaObj: [String: Any]? {
        domainMeta?.parsedMetaObject
    }

    private var frameCount: Int? {
        let isSequenceLike = (compoundKind == .imageSequence)
            || traits.contains(.imageSequence)
            || ["gif", "webp", "apng", "exr", "dpx", "tga"].contains(normExt)
        if let n = (detail["frameCount"] as? NSNumber) ?? (detail["frame_count"] as? NSNumber),
           n.intValue > (isSequenceLike ? 0 : 1)
        {
            return n.intValue
        }
        let frameMembers = members.filter { $0.role.lowercased() == "frame" }
        if !frameMembers.isEmpty { return frameMembers.count }
        if compoundKind == .imageSequence && !members.isEmpty { return members.count }
        return nil
    }

    private var detailFPS: Double? {
        if let n = (detail["fps"] as? NSNumber) ?? (detail["frameRate"] as? NSNumber) ?? (detail["frame_rate"] as? NSNumber), n.doubleValue > 0 {
            return n.doubleValue
        }
        if let n = metaObj?["fps"] as? NSNumber, n.doubleValue > 0 { return n.doubleValue }
        return probedFPS
    }

    private var isVfr: Bool {
        (detail["isVfr"] as? Bool) ?? ((detail["isVfr"] as? NSNumber)?.boolValue ?? false)
            || ((metaObj?["isVfr"] as? Bool) ?? false)
    }

    private var videoCodec: String? {
        (detail["videoCodec"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            ?? domainMeta?.videoCodec
    }

    private var videoBitrateKbps: Int? {
        if let n = (detail["videoBitrateKbps"] as? NSNumber) ?? (metaObj?["videoBitrateKbps"] as? NSNumber), n.intValue > 0 {
            return n.intValue
        }
        return nil
    }

    private var bitDepth: Int? {
        if let n = (detail["bitDepth"] as? NSNumber) ?? (metaObj?["bitDepth"] as? NSNumber), n.intValue > 0 {
            return n.intValue
        }
        return nil
    }

    private var hdrTransfer: String? {
        (detail["hdrTransfer"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            ?? (metaObj?["hdrTransfer"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

    private var logProfile: String? {
        (detail["logProfile"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            ?? domainMeta?.logProfile
    }

    private var hasAudioFlag: Bool? {
        if let b = detail["hasAudio"] as? Bool { return b }
        if let n = detail["hasAudio"] as? NSNumber { return n.boolValue }
        if let b = metaObj?["hasAudio"] as? Bool { return b }
        return nil
    }

    private var hasAlphaFlag: Bool {
        if let b = detail["hasAlpha"] as? Bool, b { return true }
        if let n = detail["hasAlpha"] as? NSNumber, n.boolValue { return true }
        return traits.contains(.hasAlpha)
    }

    private var audioCodec: String? {
        (detail["audioCodec"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            ?? (metaObj?["audioCodec"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

    private var audioChannels: Int? {
        if let n = (detail["audioChannels"] as? NSNumber) ?? (metaObj?["audioChannels"] as? NSNumber), n.intValue > 0 {
            return n.intValue
        }
        return nil
    }

    private var audioSampleRate: Int? {
        if let n = (detail["audioSampleRate"] as? NSNumber) ?? (metaObj?["audioSampleRate"] as? NSNumber), n.intValue > 0 {
            return n.intValue
        }
        return nil
    }

    private var audioBitsPerSample: Int? {
        if let n = (detail["audioBitsPerSample"] as? NSNumber) ?? (metaObj?["audioBitsPerSample"] as? NSNumber), n.intValue > 0 {
            return n.intValue
        }
        return nil
    }

    private var startTimecode: String? {
        (detail["startTimecode"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            ?? (metaObj?["startTimecode"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

    private var reelName: String? {
        (detail["reelName"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            ?? (metaObj?["reelName"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

    private var rotationDeg: Int? {
        if let n = (detail["rotationDeg"] as? NSNumber) ?? (metaObj?["rotationDeg"] as? NSNumber), n.intValue != 0 {
            return n.intValue
        }
        return nil
    }

    private var resolutionAndAspectText: String? {
        guard let w = (detail["width"] as? NSNumber)?.intValue,
              let h = (detail["height"] as? NSNumber)?.intValue,
              w > 0, h > 0
        else { return nil }
        let ratio = Double(w) / Double(h)
        let aspectLabel: String = {
            if abs(ratio - (16.0 / 9.0)) < 0.04 { return "16:9" }
            if abs(ratio - (9.0 / 16.0)) < 0.03 { return "9:16" }
            if abs(ratio - 2.39) < 0.06 { return "2.39:1" }
            if abs(ratio - 1.0) < 0.03 { return "1:1" }
            if abs(ratio - (4.0 / 3.0)) < 0.04 { return "4:3" }
            if abs(ratio - (3.0 / 4.0)) < 0.04 { return "3:4" }
            return String(format: "%.2f:1", ratio)
        }()
        let longEdge = max(w, h)
        let tier: String? = longEdge >= 7600 ? "8K" : (longEdge >= 3800 ? "4K" : (longEdge >= 2500 ? "2K" : (longEdge >= 1900 ? "1080p" : nil)))
        if let tier {
            return "\(w)×\(h) (\(aspectLabel) · \(tier))"
        }
        return "\(w)×\(h) (\(aspectLabel))"
    }

    private var colorDepthSummary: String? {
        var parts: [String] = []
        if let bd = bitDepth { parts.append("\(bd)-bit") }
        if let hdr = hdrTransfer { parts.append(hdr) }
        if let log = logProfile { parts.append(log) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private var audioTrackSummary: String? {
        if hasAudioFlag == false {
            return TroveL10n.t("inspector.motion.audio_silent", fallback: "静音（无音轨）")
        }
        var parts: [String] = []
        if let ac = audioCodec { parts.append(ac.uppercased()) }
        if let ch = audioChannels {
            let chStr = ch == 1 ? "Mono" : (ch == 2 ? "Stereo" : "\(ch)ch")
            parts.append(chStr)
        }
        if let sr = audioSampleRate {
            let khz = Double(sr) / 1000.0
            parts.append(abs(khz - khz.rounded()) < 0.05 ? String(format: "%.0f kHz", khz) : String(format: "%.1f kHz", khz))
        }
        if let bps = audioBitsPerSample { parts.append("\(bps)-bit") }
        if !parts.isEmpty { return parts.joined(separator: " · ") }
        if hasAudioFlag == true {
            return TroveL10n.t("inspector.motion.audio_present", fallback: "含音轨")
        }
        return nil
    }

    private var detailLottieLayers: Int? {
        if let n = (detail["lottieLayers"] as? NSNumber) ?? (detail["layerCount"] as? NSNumber) ?? (detail["layers"] as? NSNumber), n.intValue > 0 {
            return n.intValue
        }
        return probedLottieLayers
    }

    private func openLightboxAndSeek(to seconds: Double) {
        let alreadyOpen = (appState.lightboxItemIdx == itemIdx)
        if !alreadyOpen {
            appState.openLightbox(itemIdx: itemIdx)
        }
        let info: [String: Any] = ["itemId": itemId, "seconds": seconds]
        NotificationCenter.default.post(name: Notification.Name("trove.lightboxSeekVideo"), object: nil, userInfo: info)
        if !alreadyOpen {
            let targetIdx = itemIdx
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { [weak appState] in
                guard appState?.lightboxItemIdx == targetIdx else { return }
                NotificationCenter.default.post(name: Notification.Name("trove.lightboxSeekVideo"), object: nil, userInfo: info)
            }
        }
    }

    var body: some View {
        let badgeBookmarkCount = max(shotMarkers.count, (detail["videoBookmarkCount"] as? NSNumber)?.intValue ?? 0)
        InspectorDisclosureSection(
            TroveL10n.t("inspector.motion.title", fallback: "视频规格与动态属性"),
            animationsEnabled: animationsEnabled
        ) {
            HStack(spacing: 4) {
                if badgeBookmarkCount > 0 {
                    Text("⚑ \(badgeBookmarkCount)")
                        .font(.caption2.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(TroveGlassTokens.recessedWellFill, in: Capsule())
                }
                if let fc = frameCount, fc > 1 {
                    Text(TroveL10n.f("inspector.motion.frames_badge", fallback: "%d 帧", fc))
                        .font(.caption2.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(TroveGlassTokens.recessedWellFill, in: Capsule())
                }
            }
        } content: {
            VStack(alignment: .leading, spacing: 6) {
                if let codec = videoCodec {
                    InspectorDomainKVRow(TroveL10n.t("inspector.motion.codec", fallback: "视频编码"), codec)
                }
                if let res = resolutionAndAspectText {
                    InspectorDomainKVRow(TroveL10n.t("inspector.motion.resolution", fallback: "分辨率"), res)
                }
                if let fps = detailFPS, fps > 0 {
                    let base = abs(fps - fps.rounded()) < 0.05 ? String(format: "%.0f fps", fps) : String(format: "%.2f fps", fps)
                    InspectorDomainKVRow("FPS", isVfr ? "\(base) (VFR)" : base)
                }
                if let br = videoBitrateKbps {
                    InspectorDomainKVRow(TroveL10n.t("inspector.motion.bitrate", fallback: "码率"), TroveViewFormatters.bitrate(br))
                }
                if let colorSpec = colorDepthSummary {
                    InspectorDomainKVRow(TroveL10n.t("inspector.motion.color_depth", fallback: "位深 / 色彩"), colorSpec)
                }
                if let audioSpec = audioTrackSummary {
                    InspectorDomainKVRow(TroveL10n.t("inspector.motion.audio_track", fallback: "音轨"), audioSpec)
                }
                if let tc = startTimecode {
                    InspectorDomainKVRow(TroveL10n.t("inspector.motion.start_tc", fallback: "起始时码"), tc)
                }
                if let reel = reelName {
                    InspectorDomainKVRow(TroveL10n.t("inspector.motion.reel", fallback: "卷号 / Reel"), reel)
                }
                if let rot = rotationDeg {
                    InspectorDomainKVRow(TroveL10n.t("inspector.motion.rotation", fallback: "画面旋转"), "\(rot)°")
                }
                if let fc = frameCount, fc > 0 {
                    InspectorDomainKVRow(TroveL10n.t("inspector.motion.frame_count", fallback: "序列帧数"), "\(fc)")
                }
                if let layers = detailLottieLayers, layers > 0 {
                    InspectorDomainKVRow(TroveL10n.t("inspector.motion.lottie_layers", fallback: "Lottie 图层"), "\(layers)")
                }

                FlowLayout(spacing: 4, lineSpacing: 4) {
                    if compoundKind == .imageSequence || traits.contains(.imageSequence) {
                        InspectorDomainChip(TroveL10n.t("compound.kind.sequence", fallback: "图像序列"))
                    }
                    if compoundKind == .livePhoto || traits.contains(.livePhoto) {
                        InspectorDomainChip("LIVE", monospaced: true)
                    }
                    if traits.contains(.vfxOverlay) {
                        InspectorDomainChip(TroveL10n.t("inspector.motion.vfx_overlay", fallback: "VFX 叠加"))
                    }
                    if traits.contains(.logColorSpace) || logProfile != nil {
                        InspectorDomainChip(logProfile ?? TroveL10n.t("inspector.motion.log_color", fallback: "Log 色彩"))
                    }
                    if hdrTransfer != nil || traits.contains(.hdr) {
                        InspectorDomainChip(hdrTransfer ?? "HDR", monospaced: true)
                    }
                    if hasAudioFlag == false {
                        InspectorDomainChip(TroveL10n.t("inspector.motion.silent_badge", fallback: "静音"))
                    }
                    if traits.contains(.interactiveMotion) || normExt == "lottie" || normExt == "riv" {
                        InspectorDomainChip(normExt == "riv" ? "Rive" : "Lottie")
                    }
                    if hasAlphaFlag {
                        InspectorDomainChip("Alpha")
                    }
                }

                // Compact Watch Footprint (only visible when played / watched)
                let wf = watchFootprint
                if wf.playCount > 0 || wf.watchSeconds > 0 {
                    InspectorWatchFootprintCard(
                        playCount: wf.playCount,
                        lastViewedAtMs: wf.lastViewedAtMs,
                        watchSeconds: wf.watchSeconds,
                        isWritable: appState.isWritable,
                        readOnlyReason: appState.readOnlyReasonMessage
                    ) {
                        VideoWatchTracker.shared.resetStats(
                            itemId: itemId,
                            lib: appState.libHandle,
                            isReadOnly: !appState.isWritable
                        )
                        watchResetTick &+= 1
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                            appState.loadPrimaryInspector()
                        }
                    }
                }

                // Read-only `.nfo` Sidecar Film Archive Card (only visible when `detail["nfo"]` exists)
                if let nfo = nfoMeta {
                    InspectorVideoNfoCard(nfo: nfo) { term in
                        appState.searchText = term
                    }
                }

                // Clickable Timestamped Shot Markers (opens Lightbox & seeks directly to marker!)
                if !shotMarkers.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(TroveL10n.f("inspector.motion.shot_markers", fallback: "镜头标记 (%d)", shotMarkers.count))
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .padding(.top, 2)

                        ForEach(shotMarkers.prefix(12)) { marker in
                            let dotColor = VideoBookmarkColor(rawValue: marker.color)?.swiftUIColor ?? .blue
                            let tsLabel: String = {
                                let start = TroveViewFormatters.timestamp(marker.timestampSeconds)
                                if let end = marker.endTimestampSeconds, end > marker.timestampSeconds + 0.05 {
                                    return "\(start)–\(TroveViewFormatters.timestamp(end))"
                                }
                                return start
                            }()
                            Button {
                                openLightboxAndSeek(to: marker.timestampSeconds)
                            } label: {
                                HStack(alignment: .firstTextBaseline, spacing: 6) {
                                    Circle()
                                        .fill(dotColor)
                                        .frame(width: 6.5, height: 6.5)
                                    Text(tsLabel)
                                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(Color.accentColor)
                                    Text(marker.label.isEmpty ? TroveL10n.t("inspector.motion.marker_untitled", fallback: "标记点") : marker.label)
                                        .font(.caption2.weight(.medium))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Spacer(minLength: 2)
                                    Image(systemName: "play.fill")
                                        .font(.system(size: 8))
                                        .foregroundStyle(.tertiary)
                                }
                                .padding(.horizontal, 7)
                                .padding(.vertical, 4)
                                .background(TroveGlassTokens.controlSurfaceFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            }
                            .buttonStyle(.plain)
                            .help(marker.note.isEmpty
                                ? TroveL10n.f("inspector.motion.marker_seek_tip", fallback: "点按在灯箱跳转到 %@", tsLabel)
                                : "\(tsLabel) · \(marker.note)")
                        }
                    }
                }

                if !isInLightboxStage && appState.lightboxItemIdx != itemIdx {
                    InspectorStageOpenButton(
                        itemIdx: itemIdx,
                        systemImage: "film.stack",
                        title: TroveL10n.t("inspector.motion.open_stage", fallback: "在动态舞台中检视")
                    ) { appState.openLightbox(itemIdx: itemIdx) }
                    .equatable()
                    .padding(.top, 2)
                }
            }
        }
        .task(id: "\(itemId):\(appState.extendedMeta.revision)") {
            shotMarkers = appState.extendedMeta.loadVideoBookmarks(lib: appState.libHandle, itemId: itemId)
        }
        .task(id: itemId) {
            probedFPS = nil
            probedLottieLayers = nil
            guard let path = originalPath,
                  !path.isEmpty,
                  !ICloudPlatformService.isDataless(path: path)
            else { return }
            let ext = normExt
            if ext == "json" && (traits.contains(.interactiveMotion) || detail["domain"] as? String == "motion_video") {
                let res = await Task.detached(priority: .utility) { () -> (Double?, Int?) in
                    guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
                          let sz = attrs[.size] as? NSNumber, sz.int64Value <= 8 * 1024 * 1024,
                          let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
                          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                    else { return (nil, nil) }
                    let fr = (obj["fr"] as? NSNumber)?.doubleValue
                    let layers = (obj["layers"] as? [Any])?.count
                    return (fr, layers)
                }.value
                if !Task.isCancelled {
                    probedFPS = res.0
                    probedLottieLayers = res.1
                }
            }
        }
    }

}

private struct InspectorWatchFootprintCard: View {
    let playCount: Int
    let lastViewedAtMs: Int64
    let watchSeconds: Int
    let isWritable: Bool
    let readOnlyReason: String
    let onReset: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: "eye")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)

                Text(TroveL10n.f("inspector.watch.summary", fallback: "已观看 %d 次 · 累计 %@", playCount, TroveFormat.duration(Double(watchSeconds))))
                    .font(.caption2.weight(.medium).monospacedDigit())
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Spacer(minLength: 4)

                Menu {
                    Button(role: .destructive) {
                        onReset()
                    } label: {
                        Label(TroveL10n.t("inspector.watch.reset", fallback: "清除观看记录"), systemImage: "arrow.counterclockwise")
                    }
                    .disabled(!isWritable)
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help(isWritable ? TroveL10n.t("inspector.watch.menu_hint", fallback: "观看足迹操作") : readOnlyReason)
                .accessibilityLabel(TroveL10n.t("inspector.watch.menu_hint", fallback: "观看足迹操作"))
            }

            if lastViewedAtMs > 0 {
                Text(TroveL10n.f("inspector.watch.last_viewed", fallback: "最近观看：%@", TroveFormat.dateMs(lastViewedAtMs)))
                    .font(.system(size: 10).monospacedDigit())
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(TroveGlassTokens.recessedWellFill, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    }
}

private struct InspectorVideoNfoCard: View {
    let nfo: VideoNfoMeta
    let onSearchTerm: (String) -> Void

    @ViewState private var expandPlot: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "doc.text.magnifyingglass")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(Color.accentColor)
                Text(TroveL10n.t("inspector.nfo.title", fallback: ".nfo 影片档案"))
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 4)
                if let rating = nfo.rating, rating > 0 {
                    Text(String(format: "★ %.1f", rating))
                        .font(.system(size: 10, weight: .semibold).monospacedDigit())
                        .foregroundStyle(.orange)
                }
            }

            if let title = nfo.title {
                Text(title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let orig = nfo.originalTitle, orig != nfo.title {
                Text(orig)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(alignment: .leading, spacing: 3) {
                if let year = nfo.year {
                    nfoRow(TroveL10n.t("inspector.nfo.year", fallback: "年份"), value: "\(year)", searchable: false)
                }
                if let series = nfo.series {
                    nfoRow(TroveL10n.t("inspector.nfo.series", fallback: "系列"), value: series, searchable: true)
                }
                if let studio = nfo.studio {
                    nfoRow(TroveL10n.t("inspector.nfo.studio", fallback: "厂牌"), value: studio, searchable: true)
                }
                if let director = nfo.director {
                    nfoRow(TroveL10n.t("inspector.nfo.director", fallback: "导演"), value: director, searchable: true)
                }
            }

            if !nfo.actors.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    Text(TroveL10n.t("inspector.nfo.actors", fallback: "出镜人"))
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.tertiary)
                    FlowLayout(spacing: 4, lineSpacing: 4) {
                        ForEach(nfo.actors.prefix(16), id: \.self) { actor in
                            nfoSearchChip(actor, tint: .accentColor)
                        }
                    }
                }
            }

            if !nfo.genres.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    Text(TroveL10n.t("inspector.nfo.genres", fallback: "类型"))
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.tertiary)
                    FlowLayout(spacing: 4, lineSpacing: 4) {
                        ForEach(nfo.genres.prefix(16), id: \.self) { genre in
                            nfoSearchChip(genre, tint: .secondary)
                        }
                    }
                }
            }

            if let plot = nfo.plot {
                VStack(alignment: .leading, spacing: 3) {
                    Text(TroveL10n.t("inspector.nfo.plot", fallback: "简介"))
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.tertiary)
                    Text(plot)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(expandPlot ? nil : 3)
                        .fixedSize(horizontal: false, vertical: true)
                    if plot.count > 90 {
                        Button(expandPlot
                            ? TroveL10n.t("inspector.nfo.collapse", fallback: "收起")
                            : TroveL10n.t("inspector.nfo.expand", fallback: "展开全部"))
                        {
                            expandPlot.toggle()
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(Color.accentColor)
                    }
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 7)
        .background(TroveGlassTokens.recessedWellFill, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    }

    @ViewBuilder
    private func nfoRow(_ label: String, value: String, searchable: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Spacer(minLength: 4)
            if searchable {
                Button {
                    onSearchTerm(value)
                } label: {
                    Text(value)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(Color.accentColor)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .buttonStyle(.plain)
                .help(TroveL10n.f("inspector.nfo.search_chip_hint", fallback: "点按搜索「%@」", value))
            } else {
                Text(value)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.primary)
                    .lineLimit(1)
            }
        }
    }

    private func nfoSearchChip(_ text: String, tint: Color) -> some View {
        Button {
            onSearchTerm(text)
        } label: {
            Text(text)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(tint == .accentColor ? Color.accentColor : Color.primary.opacity(0.82))
                .padding(.horizontal, 6.5)
                .padding(.vertical, 2.5)
                .background(
                    tint == .accentColor ? Color.accentColor.opacity(0.11) : TroveGlassTokens.controlSurfaceFill,
                    in: Capsule()
                )
        }
        .buttonStyle(.plain)
        .help(TroveL10n.f("inspector.nfo.search_chip_hint", fallback: "点按搜索「%@」", text))
    }
}

