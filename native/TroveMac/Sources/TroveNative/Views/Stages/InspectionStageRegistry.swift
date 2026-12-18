import AppKit
import Foundation
import SwiftUI

extension Notification.Name {
    static let troveLightboxEscapePressed = Notification.Name("trove.lightbox.escapePressed")
    static let troveStageTogglePlayPause = Notification.Name("trove.stage.togglePlayPause")
}

/// Mutable synchronous response box passed via `.troveLightboxEscapePressed` so any mounted
/// inspection stage with an open in-stage search/find bar can consume `Esc` before Lightbox closes.
final class LightboxEscapeConsumeBox {
    var consumed: Bool = false
}

// MARK: - Extensible Inspection Stage Context & Registry

/// Context describing an asset entering the Lightbox / Inspection Stage.
struct AssetStageContext: Equatable, Sendable {
    let itemIdx: UInt32
    let itemId: String
    let name: String
    let domain: AssetDomain
    let representation: AssetRepresentation
    let traits: AssetTraits
    let compoundKind: CompoundKind
    let members: [AssetMemberRecord]
    let payload: AssetPayloadRecord?
    let domainMeta: AssetDomainMetaRecord?
    let ext: String
    let originalPath: String?
    let legacyMediaKind: LightboxMediaKind
}

/// Extensible inspection stage kinds replacing the legacy hardcoded 7-way `LightboxMediaKind` switch.
/// Every legacy 7-way stage maps 1:1 to a dedicated case; new modal stages slot in without breaking existing viewers.
enum InspectionStageKind: String, Equatable, Hashable, Sendable {
    case metal2DCanvas         // Static images, RAW/HDR/P3, pixel art, tileable, SVG, design previews
    case animatedRaster        // Multi-frame GIF / APNG / WebP / AVIF
    case videoMotionStage      // Video, Log+LUT, image sequences, Live Photo, VFX overlays
    case audioStudioStage      // Audio waveform audition, stems, transcript
    case sandboxedWebStage     // Lottie (.json/.lottie), Rive (.riv), HTML/WebArchive zero-network sandbox
    case fontFamilyStage       // Font specimen, weight matrix, variable axes, temp activation
    case pdfBookStage          // PDF / CBZ / EPUB documents
    case spatial3DStage        // 3D models (SceneKit / GLB / 3DGS), PBR material sphere, HDRI 360°
    case lutGradeStage         // 3D LUT (.cube / .3dl) real-time GPU split-wipe grading
    case shaderSandboxStage    // Safe read-only Metal fragment shader sandbox (<=4096 + 128x128 canary)
    case typographicPromptStage // Virtual Prompt templates & Markdown/Text cards
    case codeSnippetStage      // Code snippets & structured text
    case designAtomStage       // Swatch palettes, gradients, easing curves, tokens, brushes, Safetensors, ComfyUI
    case archiveBrowserStage   // ZIP / 7z / RAR archive manifest & web bookmark cards

    /// Maps back to legacy `LightboxMediaKind` for zoom/rotate/keyboard shortcuts compatibility.
    var legacyMediaKindEquivalent: LightboxMediaKind {
        switch self {
        case .metal2DCanvas:
            return .staticImage
        case .animatedRaster:
            return .animatedImage
        case .videoMotionStage:
            return .video
        case .audioStudioStage:
            return .audio
        case .sandboxedWebStage, .lutGradeStage, .shaderSandboxStage:
            return .staticImage
        case .fontFamilyStage:
            return .font
        case .pdfBookStage:
            return .pdf
        case .spatial3DStage:
            return .model3d
        case .typographicPromptStage, .codeSnippetStage, .designAtomStage, .archiveBrowserStage:
            return .staticImage
        }
    }

    var supportsZoomAndRotate: Bool {
        self == .metal2DCanvas || self == .animatedRaster
    }

    var badgeLabel: String? {
        switch self {
        case .metal2DCanvas: return nil
        case .animatedRaster: return TroveL10n.t("stage.badge.animated", fallback: "动图")
        case .videoMotionStage: return TroveL10n.t("stage.badge.video", fallback: "视频")
        case .audioStudioStage: return TroveL10n.t("stage.badge.audio", fallback: "音频")
        case .sandboxedWebStage: return TroveL10n.t("stage.badge.interactive_motion", fallback: "动效 / 沙箱")
        case .fontFamilyStage: return TroveL10n.t("stage.badge.font", fallback: "字体")
        case .pdfBookStage: return TroveL10n.t("stage.badge.book", fallback: "画册 / 文档")
        case .spatial3DStage: return TroveL10n.t("stage.badge.spatial3d", fallback: "3D / 材质")
        case .lutGradeStage: return TroveL10n.t("stage.badge.lut", fallback: "3D LUT")
        case .shaderSandboxStage: return TroveL10n.t("stage.badge.shader", fallback: "Shader")
        case .typographicPromptStage: return TroveL10n.t("stage.badge.prompt", fallback: "Prompt")
        case .codeSnippetStage: return TroveL10n.t("stage.badge.code", fallback: "代码")
        case .designAtomStage: return TroveL10n.t("stage.badge.swatch", fallback: "设计原子")
        case .archiveBrowserStage: return TroveL10n.t("stage.badge.archive", fallback: "归档 / 书签")
        }
    }
}

/// Declarative outbound action specification for last-mile creative handoff.
struct OutboundActionSpec: Identifiable, Hashable, Sendable {
    let id: String
    let title: String
    let sfSymbol: String
    let shortcutHint: String?
}

/// 4-tier priority Inspection Stage Registry:
///   1. Virtual Payload Kind (Prompt / Note / Code / Swatch / Gradient / Curve / Tokens / Bookmark)
///   2. Compound Kind (FontFamily / AudioStems / PBR / Model3D / RAW+JPG / ImageSequence)
///   3. Probed Traits & Legacy MediaKind (animated, video, audio, font, pdf, 3D, code, prompt)
///   4. Domain & Extension fallback (defaults safely to `.metal2DCanvas`)
enum InspectionStageRegistry {
    static func resolve(context: AssetStageContext) -> InspectionStageKind {
        // Tier 1: Virtual inline assets route directly to their native lightweight stage.
        if context.representation == .virtual || context.traits.contains(.isVirtual),
           let payload = context.payload
        {
            switch payload.typedKind {
            case .promptTemplate, .markdownNote:
                return .typographicPromptStage
            case .codeSnippet:
                return .codeSnippetStage
            case .palette, .gradient, .easingCurve, .designTokens, .comfyWorkflow:
                return .designAtomStage
            case .webBookmark, .cloudRef, .archiveManifest:
                return .archiveBrowserStage
            case nil:
                break
            }
        }

        // Tier 2: Compound bundle role routing.
        switch context.compoundKind {
        case .fontFamily:
            return .fontFamilyStage
        case .audioStems:
            return .audioStudioStage
        case .pbrMaterialSet, .model3dBundle:
            return .spatial3DStage
        case .rawJpgPair:
            return .metal2DCanvas
        case .imageSequence, .livePhoto:
            return .videoMotionStage
        case .archiveContainer:
            return .archiveBrowserStage
        default:
            break
        }

        let ext = AssetTaxonomy.normalizeExt(context.ext)

        // Tier 2.5: Interactive vector motion (Lottie / Rive) & HTML/WebArchive zero-network sandbox.
        if sandboxedWebKind(for: context) != nil {
            return .sandboxedWebStage
        }

        // Tier 3: Exact legacy 7-way probe parity + probed traits across D1..=D8.
        switch context.legacyMediaKind {
        case .animatedImage: return .animatedRaster
        case .video: return .videoMotionStage
        case .audio: return .audioStudioStage
        case .pdf: return .pdfBookStage
        case .font: return .fontFamilyStage
        case .model3d: return .spatial3DStage
        case .staticImage: break
        }

        if context.domain == .typography || AssetTaxonomy.fontExts.contains(ext) {
            return .fontFamilyStage
        }
        if context.traits.contains(.lut3D) || ext == "cube" || ext == "3dl" || ext == "look" {
            return .lutGradeStage
        }
        if context.traits.contains(.shaderLive)
            || ["glsl", "wgsl", "metal", "hlsl", "frag", "vert", "fsh", "vsh", "msl", "fx"].contains(ext)
        {
            return .shaderSandboxStage
        }
        if context.traits.contains(.scene3D)
            || context.traits.contains(.pbrMaterial)
            || (context.traits.contains(.hdri360) && !(ext == "exr" && context.originalPath == nil))
            || context.traits.contains(.gaussianSplat)
            || AssetTaxonomy.model3dExts.contains(ext)
            || ["splat", "hdr"].contains(ext)
        {
            return .spatial3DStage
        }
        if context.traits.contains(.ebookSpread)
            || ["epub", "cbz", "cbr", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "key", "numbers", "pages", "rtf", "csv", "tsv"].contains(ext)
        {
            return .pdfBookStage
        }
        if context.traits.contains(.archiveInspectable)
            || context.traits.contains(.webBookmark)
            || ["zip", "7z", "rar", "eaglepack", "trovepack", "url", "webloc"].contains(ext)
        {
            return .archiveBrowserStage
        }
        if context.traits.contains(.imageSequence)
            || (context.traits.contains(.livePhoto) && !ApplePhotosURI.isApplePhotosPath(context.originalPath))
            || context.traits.contains(.vfxOverlay)
            || context.traits.contains(.logColorSpace)
            || (ext == "ts" && context.domain == .motionVideo)
        {
            return .videoMotionStage
        }
        if context.traits.contains(.interactiveMotion) {
            return .sandboxedWebStage
        }
        if context.traits.contains(.audioWaveform)
            || context.traits.contains(.audioStems)
            || context.domain == .audioSound
        {
            return .audioStudioStage
        }
        if context.traits.contains(.paletteSwatch)
            || context.traits.contains(.easingCurve)
            || context.traits.contains(.designTokens)
            || context.traits.contains(.brushPack)
            || context.traits.contains(.aigcModel)
            || context.traits.contains(.workflowGraph)
            || ["ase", "aco", "clr", "gpl", "swatches", "abr", "brush", "brushset", "sut", "safetensors", "ckpt", "pt", "pth", "gguf", "onnx"].contains(ext)
        {
            return .designAtomStage
        }
        if context.traits.contains(.promptTemplate) || ext == "prompt" || ext == "md" || ext == "txt" {
            return .typographicPromptStage
        }
        if context.traits.contains(.codeSnippet) {
            return .codeSnippetStage
        }

        // Tier 4: Domain / extension fallback.
        if AssetTaxonomy.audioExts.contains(ext) {
            return .audioStudioStage
        }
        if AssetTaxonomy.codeExts.contains(ext) && context.originalPath != nil {
            return .codeSnippetStage
        }
        return .metal2DCanvas
    }

    /// Resolves the zero-network `SandboxedWebKind` for Lottie / Rive / HTML / WebArchive / binary motion assets.
    static func sandboxedWebKind(for context: AssetStageContext) -> SandboxedWebKind? {
        let ext = AssetTaxonomy.normalizeExt(context.ext)
        switch ext {
        case "lottie":
            return .dotLottie
        case "riv":
            return .rive
        case "json":
            if context.traits.contains(.interactiveMotion) || context.domain == .motionVideo {
                return .lottieJSON
            }
            return nil
        case "html", "htm", "mhtml", "mht":
            return .htmlSnippet
        case "svga", "pag":
            // Route to SandboxedWebStageView's native binary-motion fallback without requesting lottie-web runtime.
            return .htmlSnippet
        case "webarchive":
            return .webArchive
        default:
            if context.traits.contains(.interactiveMotion) {
                return .lottieJSON
            }
            return nil
        }
    }

    static func outboundActions(for context: AssetStageContext) -> [OutboundActionSpec] {
        let stage = resolve(context: context)
        switch stage {
        case .videoMotionStage:
            return [
                OutboundActionSpec(id: "video_copy_frame", title: TroveL10n.t("video.outbound.copy_frame", fallback: "复制当前帧 (⌘⇧C)"), sfSymbol: "doc.on.doc", shortcutHint: "⌘⇧C"),
                OutboundActionSpec(id: "video_save_frame", title: TroveL10n.t("motion.capture_frame", fallback: "截取当前帧入库"), sfSymbol: "camera", shortcutHint: nil),
            ]
        case .typographicPromptStage:
            return [
                OutboundActionSpec(id: "copy_rendered", title: TroveL10n.t("stage.action.copy_text", fallback: "复制文本"), sfSymbol: "doc.on.doc", shortcutHint: "⌘C"),
            ]
        case .codeSnippetStage:
            return [
                OutboundActionSpec(id: "copy_code", title: TroveL10n.t("stage.action.copy_code", fallback: "复制代码"), sfSymbol: "chevron.left.forwardslash.chevron.right", shortcutHint: "⌘C"),
            ]
        case .designAtomStage:
            return [
                OutboundActionSpec(id: "copy_css", title: TroveL10n.t("stage.action.copy_css", fallback: "复制 CSS"), sfSymbol: "paintpalette", shortcutHint: "⌘C"),
            ]
        case .archiveBrowserStage:
            return [
                OutboundActionSpec(id: "open_url", title: TroveL10n.t("stage.action.open_link", fallback: "打开链接"), sfSymbol: "safari", shortcutHint: nil),
            ]
        case .fontFamilyStage:
            return [
                OutboundActionSpec(id: "font_toggle_activate", title: TroveL10n.t("font.action.activate_temp", fallback: "临时激活"), sfSymbol: "textformat.abc", shortcutHint: nil),
                OutboundActionSpec(id: "font_copy_css", title: TroveL10n.t("font.action.copy_css", fallback: "复制 @font-face"), sfSymbol: "doc.on.doc", shortcutHint: nil),
            ]
        case .metal2DCanvas where AssetTaxonomy.normalizeExt(context.ext) == "svg":
            return [
                OutboundActionSpec(id: "svg_copy_clean", title: TroveL10n.t("stage.2d.svg_copy_code", fallback: "复制 SVG"), sfSymbol: "chevron.left.forwardslash.chevron.right", shortcutHint: nil),
                OutboundActionSpec(id: "svg_copy_jsx", title: TroveL10n.t("stage.2d.svg_copy_jsx", fallback: "复制 React"), sfSymbol: "atom", shortcutHint: nil),
                OutboundActionSpec(id: "svg_copy_swiftui", title: TroveL10n.t("stage.2d.svg_copy_swiftui", fallback: "复制 SwiftUI"), sfSymbol: "swift", shortcutHint: nil),
                OutboundActionSpec(id: "svg_copy_png", title: TroveL10n.t("stage.2d.svg_copy_png", fallback: "复制 PNG"), sfSymbol: "photo", shortcutHint: nil),
            ]
        default:
            return []
        }
    }
}

// MARK: - Virtual Web Bookmark / Cloud Reference Stage Card

/// Lightweight SwiftUI stage card for virtual web bookmarks & cloud references
/// (other virtual kinds route to dedicated stages: TypographicPrompt, CodeSandbox, DesignAtom).
struct VirtualPayloadStageView: View {
    let context: AssetStageContext
    let onCopyText: (String) -> Void
    let onUpdatePayload: ((String) -> Void)?

    @Environment(\.colorScheme) private var colorScheme
    @ViewState private var isEditingPayload: Bool = false
    @ViewState private var editDraft: String = ""

    private var payload: AssetPayloadRecord? { context.payload }
    private var kind: VirtualPayloadKind? { payload?.typedKind }

    private var primaryText: String {
        guard let payload else { return "" }
        return payload.bodyText.isEmpty ? (payload.bodyJson ?? payload.previewText) : payload.bodyText
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                Image(systemName: kind?.sfSymbol ?? context.domain.sfSymbol)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(context.domain.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text(context.name.isEmpty ? (kind?.displayName ?? "Virtual Asset") : context.name)
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(kind?.displayName ?? payload?.payloadKind ?? "")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if onUpdatePayload != nil {
                    if isEditingPayload {
                        Button {
                            isEditingPayload = false
                        } label: {
                            Text(TroveL10n.t("common.cancel", fallback: "取消"))
                                .font(.caption.weight(.medium))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(TroveGlassTokens.controlSurfaceFill, in: Capsule())
                                .foregroundStyle(.primary)
                        }
                        .buttonStyle(.plain)

                        Button {
                            onUpdatePayload?(editDraft)
                            isEditingPayload = false
                        } label: {
                            Label(TroveL10n.t("common.save", fallback: "保存"), systemImage: "checkmark")
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(Color.accentColor, in: Capsule())
                                .foregroundStyle(.white)
                        }
                        .buttonStyle(.plain)
                    } else {
                        Button {
                            editDraft = primaryText
                            isEditingPayload = true
                        } label: {
                            Label(TroveL10n.t("common.edit", fallback: "编辑"), systemImage: "pencil")
                                .font(.caption.weight(.medium))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(TroveGlassTokens.controlSurfaceFill, in: Capsule())
                                .foregroundStyle(.primary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                Button {
                    onCopyText(isEditingPayload ? editDraft : primaryText)
                } label: {
                    Label(TroveL10n.t("stage.action.copy_output", fallback: "一键复制"), systemImage: "doc.on.doc")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Color.accentColor, in: Capsule())
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
            }

            Divider().overlay(TroveGlassTokens.stageDivider)

            if isEditingPayload {
                TextEditor(text: $editDraft)
                    .font(.system(.callout, design: .monospaced))
                    .scrollContentBackground(.hidden)
                    .padding(10)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.04))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(Color.accentColor.opacity(0.45), lineWidth: 1)
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let payload {
                VStack(alignment: .leading, spacing: 12) {
                    if !payload.previewText.isEmpty {
                        Text(payload.previewText)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    if !payload.bodyText.isEmpty {
                        Text(payload.bodyText)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(Color.accentColor)
                            .textSelection(.enabled)
                        if let url = URL(string: payload.bodyText.trimmingCharacters(in: .whitespacesAndNewlines)),
                           url.scheme == "https" || url.scheme == "http"
                        {
                            Button {
                                NSWorkspace.shared.open(url)
                            } label: {
                                Label(TroveL10n.t("stage.action.open_link", fallback: "在浏览器打开"), systemImage: "safari")
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                Text(TroveL10n.t("stage.virtual.empty", fallback: "暂无可预览的内联数据"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .troveOnChange(of: context.itemId) { _, _ in
            isEditingPayload = false
            editDraft = ""
        }
        .padding(24)
        .frame(maxWidth: 780, maxHeight: 560)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color(nsColor: .windowBackgroundColor).opacity(colorScheme == .dark ? 0.92 : 0.96))
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(TroveGlassTokens.darkStageBorder, lineWidth: 1)
                )
        )
        .shadow(color: .black.opacity(colorScheme == .dark ? 0.45 : 0.16), radius: 24, y: 10)
    }
}
