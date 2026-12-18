import AppKit
import SwiftUI

// MARK: - Shared Surface & Section Primitives

struct AISectionHeader<Trailing: View>: View {
    let title: String
    let subtitle: String?
    @ViewBuilder let trailing: () -> Trailing

    init(
        _ title: String,
        subtitle: String? = nil,
        @ViewBuilder trailing: @escaping () -> Trailing
    ) {
        self.title = title
        self.subtitle = subtitle
        self.trailing = trailing
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            if let subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            Spacer(minLength: 8)
            trailing()
        }
        .padding(.horizontal, 2)
    }
}

extension AISectionHeader where Trailing == EmptyView {
    init(_ title: String, subtitle: String? = nil) {
        self.title = title
        self.subtitle = subtitle
        self.trailing = { EmptyView() }
    }
}

struct AISurfaceCard<Content: View>: View {
    let padded: Bool
    @ViewBuilder let content: () -> Content

    init(padded: Bool = true, @ViewBuilder content: @escaping () -> Content) {
        self.padded = padded
        self.content = content
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        Group {
            if padded {
                content()
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
            } else {
                content()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.045), in: shape)
        .overlay(
            shape.strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
        )
    }
}

struct AISurfaceDivider: View {
    var inset: CGFloat = 14

    var body: some View {
        Divider()
            .opacity(0.55)
            .padding(.horizontal, inset)
    }
}

// MARK: - Status Badges

struct AIStatusBadge: View {
    enum Style {
        case neutral
        case accent
        case active
        case warning
    }

    let text: String
    let style: Style

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    init(_ text: String, style: Style = .neutral) {
        self.text = text
        self.style = style
    }

    private var accentForeground: Color {
        let base = NSColor.controlAccentColor.usingColorSpace(.sRGB) ?? NSColor.systemBlue
        if colorScheme == .dark {
            let fraction: CGFloat = (contrast == .increased) ? 0.62 : 0.48
            return Color(nsColor: base.blended(withFraction: fraction, of: .white) ?? base)
        }
        if contrast == .increased {
            return Color(nsColor: base.blended(withFraction: 0.18, of: .black) ?? base)
        }
        return Color.accentColor
    }

    var body: some View {
        switch style {
        case .neutral:
            Text(text)
                .font(.caption2.weight(.medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 7)
                .padding(.vertical, 2.5)
                .background(Color.primary.opacity(0.06), in: Capsule())
                .overlay(
                    Capsule()
                        .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5)
                )
        case .accent:
            Text(text)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(accentForeground)
                .padding(.horizontal, 7)
                .padding(.vertical, 2.5)
                .background(
                    Color.accentColor.opacity(colorScheme == .dark ? 0.22 : 0.12),
                    in: Capsule()
                )
                .overlay(
                    Capsule()
                        .strokeBorder(
                            (colorScheme == .dark ? accentForeground : Color.accentColor)
                                .opacity(contrast == .increased ? 0.55 : (colorScheme == .dark ? 0.38 : 0.28)),
                            lineWidth: 0.5
                        )
                )
        case .active:
            HStack(spacing: 5) {
                Circle()
                    .fill(Color.green)
                    .frame(width: 6, height: 6)
                Text(text)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.primary)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Color.primary.opacity(0.055), in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5)
            )
        case .warning:
            HStack(spacing: 4) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 9.5))
                    .foregroundStyle(.orange)
                Text(text)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.primary)
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 2.5)
            .background(Color.orange.opacity(0.10), in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(Color.orange.opacity(0.28), lineWidth: 0.5)
            )
        }
    }
}

// MARK: - Coverage Progress Meter (3pt Capsule, aligned with InspectorScopeOverview)

struct AICoverageMeter: View {
    let current: Int
    let total: Int
    var isMismatch: Bool = false

    private var fraction: Double {
        guard total > 0 else { return 0 }
        return min(1.0, max(0.0, Double(current) / Double(total)))
    }

    var body: some View {
        GeometryReader { geo in
            let fillWidth = current > 0 ? max(3, geo.size.width * CGFloat(fraction)) : 0
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.primary.opacity(0.08))
                if fillWidth > 0 {
                    Capsule()
                        .fill(isMismatch ? Color.orange : Color.accentColor)
                        .frame(width: min(geo.size.width, fillWidth))
                }
            }
        }
        .frame(height: 3)
        .troveMotion(.easeOut(duration: 0.16), value: fraction)
    }
}

// MARK: - Inline Warning Strip (Shared across Sheet & Popover)

struct AIWarningBanner<Trailing: View>: View {
    let message: String
    @ViewBuilder let trailing: () -> Trailing

    init(_ message: String, @ViewBuilder trailing: @escaping () -> Trailing) {
        self.message = message
        self.trailing = trailing
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        HStack(alignment: .center, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(.orange)
            Text(message)
                .font(.caption)
                .foregroundStyle(.primary)
                .lineLimit(2)
            Spacer(minLength: 6)
            trailing()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Color.orange.opacity(0.10), in: shape)
        .overlay(
            shape.strokeBorder(Color.orange.opacity(0.28), lineWidth: 0.6)
        )
    }
}

extension AIWarningBanner where Trailing == EmptyView {
    init(_ message: String) {
        self.message = message
        self.trailing = { EmptyView() }
    }
}

// MARK: - Unified Activity, Thermal & Download Queue Banner

struct AIActivityBanner: View {
    enum Style {
        case standard
        case compact
    }

    let appState: AppState
    let style: Style

    @ObservedObject private var models: AIModelManager
    @ObservedObject private var semantic: SemanticSearchEngine
    @ObservedObject private var face: FaceRecognitionEngine
    @ObservedObject private var vision: VisionIntelligence
    @ObservedObject private var culling: SmartCullingEngine
    @ObservedObject private var vlm: LocalVLMHub
    @ObservedObject private var scheduler: TroveBackgroundScheduler

    init(appState: AppState, style: Style = .standard) {
        self.appState = appState
        self.style = style
        self._models = ObservedObject(wrappedValue: appState.aiModels)
        self._semantic = ObservedObject(wrappedValue: appState.semanticEngine)
        self._face = ObservedObject(wrappedValue: appState.faceEngine)
        self._vision = ObservedObject(wrappedValue: appState.vision)
        self._culling = ObservedObject(wrappedValue: SmartCullingEngine.shared)
        self._vlm = ObservedObject(wrappedValue: LocalVLMHub.shared)
        self._scheduler = ObservedObject(wrappedValue: TroveBackgroundScheduler.shared)
    }

    @MainActor
    static func activeTaskCount(
        models: AIModelManager,
        semantic: SemanticSearchEngine,
        face: FaceRecognitionEngine,
        vision: VisionIntelligence,
        culling: SmartCullingEngine? = nil,
        vlm: LocalVLMHub? = nil
    ) -> Int {
        let resolvedCulling = culling ?? SmartCullingEngine.shared
        let resolvedVLM = vlm ?? LocalVLMHub.shared
        var count = 0
        if models.downloadProgress.isActive { count += 1 }
        if semantic.isBuilding { count += 1 }
        if semantic.isIndexingVideoKeyframes { count += 1 }
        if face.isScanning { count += 1 }
        if vision.isIndexingOCR { count += 1 }
        if vision.isIndexingVision { count += 1 }
        if resolvedCulling.isAnalyzing { count += 1 }
        if resolvedVLM.isEnriching { count += 1 }
        return count
    }

    @MainActor
    static func hasContent(
        models: AIModelManager,
        semantic: SemanticSearchEngine,
        face: FaceRecognitionEngine,
        vision: VisionIntelligence,
        culling: SmartCullingEngine? = nil,
        vlm: LocalVLMHub? = nil
    ) -> Bool {
        activeTaskCount(
            models: models,
            semantic: semantic,
            face: face,
            vision: vision,
            culling: culling,
            vlm: vlm
        ) > 0
            || (!models.downloadProgress.isActive && models.downloadProgress.error != nil)
    }

    private var hasDownloadError: Bool {
        !models.downloadProgress.isActive && models.downloadProgress.error != nil
    }

    private var activeTasks: [ActiveTaskKind] {
        var list: [ActiveTaskKind] = []
        if models.downloadProgress.isActive { list.append(.download) }
        if semantic.isBuilding { list.append(.semantic) }
        if semantic.isIndexingVideoKeyframes { list.append(.videoKeyframes) }
        if face.isScanning { list.append(.face) }
        if vision.isIndexingOCR { list.append(.ocr) }
        if vision.isIndexingVision { list.append(.vision) }
        if culling.isAnalyzing { list.append(.culling) }
        if vlm.isEnriching { list.append(.vlm) }
        return list
    }

    private enum ActiveTaskKind: String, Identifiable {
        case download
        case semantic
        case videoKeyframes
        case face
        case ocr
        case vision
        case culling
        case vlm

        var id: String { rawValue }
    }

    private var isCompact: Bool { style == .compact }

    var body: some View {
        let tasks = activeTasks
        if hasDownloadError || !tasks.isEmpty {
            VStack(alignment: .leading, spacing: isCompact ? 8 : 10) {
                if hasDownloadError {
                    downloadErrorCard
                }
                if !tasks.isEmpty {
                    if scheduler.throttleLevel == .memoryPressure {
                        AIWarningBanner(scheduler.throttleLevel.label)
                    } else if scheduler.throttleLevel == .paused {
                        AIWarningBanner("系统处于高热状态（\(scheduler.thermalStateDisplayLabel)），后台 AI 算力已自动暂停，降温后自动恢复。")
                    }
                    activeTasksCard(tasks)
                }
            }
            .troveMotion(.easeOut(duration: 0.16), value: tasks.count)
            .troveMotion(.easeOut(duration: 0.16), value: hasDownloadError)
        }
    }

    // MARK: - Download Error Card

    private var downloadErrorCard: some View {
        let p = models.downloadProgress
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        let packName = p.packId.flatMap { AIModelManager.spec(for: $0)?.displayName }

        return VStack(alignment: .leading, spacing: isCompact ? 5 : 6) {
            HStack(alignment: .center, spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(isCompact ? .caption : .subheadline)
                    .foregroundStyle(.orange)

                Text(packName.map {
                    TroveL10n.f("ai.task.install_incomplete_named", fallback: "%@ 安装未完成", $0)
                } ?? TroveL10n.t("ai.task.install_incomplete", fallback: "模型安装未完成"))
                    .font(isCompact ? .caption.weight(.medium) : .subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Spacer(minLength: 6)

                if let pid = p.packId {
                    Button(TroveL10n.t("common.retry", fallback: "重试")) {
                        models.startInstall(packId: pid)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(isCompact ? .mini : .small)
                }

                Button {
                    models.dismissDownloadError()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: isCompact ? 9.5 : 10.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(TroveL10n.t("ai.task.dismiss_error", fallback: "关闭错误提示"))
                .accessibilityLabel(TroveL10n.t("ai.task.dismiss_error_a11y", fallback: "关闭下载错误提示"))
            }

            if let err = p.error, !err.isEmpty {
                Text(err)
                    .font(isCompact ? .caption2 : .caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
        .padding(.horizontal, isCompact ? 10 : 14)
        .padding(.vertical, isCompact ? 9 : 11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.10), in: shape)
        .overlay(
            shape.strokeBorder(Color.orange.opacity(0.28), lineWidth: 0.6)
        )
    }

    // MARK: - Active Tasks Container

    private func activeTasksCard(_ tasks: [ActiveTaskKind]) -> some View {
        let corner: CGFloat = isCompact ? 10 : 12
        let shape = RoundedRectangle(cornerRadius: corner, style: .continuous)
        let fillOpacity: Double = isCompact ? 0.07 : 0.055

        return VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(tasks.enumerated()), id: \.element.id) { idx, kind in
                if idx > 0 {
                    Divider()
                        .opacity(0.55)
                        .padding(.horizontal, isCompact ? 10 : 14)
                }
                taskRow(kind)
                    .padding(.horizontal, isCompact ? 10 : 14)
                    .padding(.vertical, isCompact ? 9 : 11)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(fillOpacity), in: shape)
        .overlay(
            shape.strokeBorder(
                isCompact ? Color.primary.opacity(0.10) : Color.accentColor.opacity(0.22),
                lineWidth: isCompact ? 0.5 : 0.75
            )
        )
    }

    @ViewBuilder
    private func taskRow(_ kind: ActiveTaskKind) -> some View {
        switch kind {
        case .download: downloadTaskRow
        case .semantic: semanticTaskRow
        case .videoKeyframes: videoKeyframesTaskRow
        case .face: faceTaskRow
        case .ocr: ocrTaskRow
        case .vision: visionTaskRow
        case .culling: cullingTaskRow
        case .vlm: vlmTaskRow
        }
    }

    private var downloadTaskRow: some View {
        let p = models.downloadProgress
        let isIndeterminate = p.isOptimizingStage || p.totalBytes <= 0

        return VStack(alignment: .leading, spacing: isCompact ? 5 : 7) {
            HStack(alignment: .center, spacing: 6) {
                Image(systemName: "arrow.down.circle")
                    .font(.system(size: isCompact ? 13 : 14, weight: .medium))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(Color.accentColor)
                    .frame(width: isCompact ? 16 : 18)

                Text(p.friendlyPhaseTitle)
                    .font(isCompact ? .caption.weight(.medium) : .subheadline.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.tail)

                if let queueText = p.queueStatusText {
                    Text(queueText)
                        .font(.caption2.monospacedDigit().weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(Color.primary.opacity(0.06), in: Capsule())
                }

                Spacer(minLength: 6)

                if !p.isOptimizingStage && p.speedMBps > 0.05 {
                    Text(String(format: "%.1f MB/s", p.speedMBps))
                        .font((isCompact ? Font.caption2 : Font.caption).monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                Button(TroveL10n.t("common.cancel", fallback: "取消")) {
                    models.cancelDownload()
                }
                .buttonStyle(.bordered)
                .controlSize(isCompact ? .mini : .small)
                .accessibilityLabel(TroveL10n.t("ai.task.cancel_download_a11y", fallback: "取消模型下载"))
            }

            if isIndeterminate {
                ProgressView()
                    .progressViewStyle(.linear)
                    .controlSize(isCompact ? .small : .regular)
            } else {
                ProgressView(value: p.fraction)
                    .progressViewStyle(.linear)
                    .controlSize(isCompact ? .small : .regular)

                HStack {
                    Text("\(TroveFormat.formatStorageBytes(p.downloadedBytes)) / \(TroveFormat.formatStorageBytes(p.totalBytes))")
                        .font((isCompact ? Font.caption2 : Font.caption).monospacedDigit())
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("\(Int((p.fraction * 100).rounded()))%")
                        .font((isCompact ? Font.caption2 : Font.caption).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var semanticTaskRow: some View {
        let total = semantic.totalCandidates
        let hasTotal = total > 0
        let pct = Int((semantic.buildProgress * 100).rounded())

        return VStack(alignment: .leading, spacing: isCompact ? 5 : 7) {
            HStack(alignment: .center, spacing: 6) {
                Image(systemName: "sparkle.magnifyingglass")
                    .font(.system(size: isCompact ? 13 : 14, weight: .medium))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(Color.accentColor)
                    .frame(width: isCompact ? 16 : 18)

                Text(TroveL10n.t("ai.task.semantic_building", fallback: "正在建立语义索引"))
                    .font(isCompact ? .caption.weight(.medium) : .subheadline.weight(.medium))
                    .lineLimit(1)

                Spacer(minLength: 6)

                Button(TroveL10n.t("intelligence.popover.btn.pause", fallback: "暂停")) {
                    semantic.cancelBuild()
                }
                .buttonStyle(.bordered)
                .controlSize(isCompact ? .mini : .small)
                .help(TroveL10n.t("ai.task.semantic_pause_help", fallback: "暂停并保存已完成的索引进度"))
                .accessibilityLabel(TroveL10n.t("ai.task.semantic_pause_a11y", fallback: "暂停语义索引构建"))
            }

            if hasTotal {
                ProgressView(value: min(1.0, max(0.0, semantic.buildProgress)))
                    .progressViewStyle(.linear)
                    .controlSize(isCompact ? .small : .regular)
            } else {
                ProgressView()
                    .progressViewStyle(.linear)
                    .controlSize(isCompact ? .small : .regular)
            }

            HStack {
                Text(hasTotal
                    ? TroveL10n.f("ai.task.processed_n_of_m", fallback: "已处理 %@ / %@ 项", TroveFormat.count(semantic.indexedCount), TroveFormat.count(total))
                    : TroveL10n.t("ai.task.preparing_assets", fallback: "正在准备素材列表…"))
                    .font((isCompact ? Font.caption2 : Font.caption).monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer()
                if semantic.itemsPerSec > 0.1 {
                    Text(isCompact
                        ? TroveL10n.f("ai.task.rate_pct", fallback: "%.1f 项/秒 · %d%%", semantic.itemsPerSec, pct)
                        : TroveL10n.f("aistudio.sem.rate_eta", fallback: "%.1f 项/秒 · 剩余约 %d 秒", semantic.itemsPerSec, Int(semantic.etaSeconds.rounded())))
                        .font((isCompact ? Font.caption2 : Font.caption).monospacedDigit())
                        .foregroundStyle(.secondary)
                } else if hasTotal {
                    Text("\(pct)%")
                        .font((isCompact ? Font.caption2 : Font.caption).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var videoKeyframesTaskRow: some View {
        VStack(alignment: .leading, spacing: isCompact ? 5 : 7) {
            HStack(alignment: .center, spacing: 6) {
                Image(systemName: "film")
                    .font(.system(size: isCompact ? 13 : 14, weight: .medium))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(Color.accentColor)
                    .frame(width: isCompact ? 16 : 18)

                Text(TroveL10n.t("ai.task.video_kf_encoding", fallback: "正在编码视频关键帧语义"))
                    .font(isCompact ? .caption.weight(.medium) : .subheadline.weight(.medium))
                    .lineLimit(1)

                Spacer(minLength: 6)

                Button(TroveL10n.t("intelligence.popover.btn.pause", fallback: "暂停")) {
                    semantic.cancelVideoKeyframeIndexing()
                }
                .buttonStyle(.bordered)
                .controlSize(isCompact ? .mini : .small)
                .accessibilityLabel(TroveL10n.t("ai.task.video_kf_pause_a11y", fallback: "暂停视频关键帧编码"))
            }
            ProgressView()
                .progressViewStyle(.linear)
                .controlSize(isCompact ? .small : .regular)
        }
    }

    private var faceTaskRow: some View {
        let total = face.totalCandidates
        let hasTotal = total > 0
        let pct = Int((face.scanProgress * 100).rounded())

        return VStack(alignment: .leading, spacing: isCompact ? 5 : 7) {
            HStack(alignment: .center, spacing: 6) {
                Image(systemName: "person.2")
                    .font(.system(size: isCompact ? 13 : 14, weight: .medium))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(Color.accentColor)
                    .frame(width: isCompact ? 16 : 18)

                Text(TroveL10n.t("ai.task.face_scanning", fallback: "正在识别人物与人脸"))
                    .font(isCompact ? .caption.weight(.medium) : .subheadline.weight(.medium))
                    .lineLimit(1)

                Spacer(minLength: 6)

                Button(TroveL10n.t("intelligence.popover.btn.pause", fallback: "暂停")) {
                    face.cancelScan()
                }
                .buttonStyle(.bordered)
                .controlSize(isCompact ? .mini : .small)
                .help(TroveL10n.t("ai.task.face_pause_help", fallback: "暂停并保存检查点进度，下次自动续扫"))
                .accessibilityLabel(TroveL10n.t("ai.task.face_pause_a11y", fallback: "暂停人物识别扫描"))
            }

            if hasTotal {
                ProgressView(value: min(1.0, max(0.0, face.scanProgress)))
                    .progressViewStyle(.linear)
                    .controlSize(isCompact ? .small : .regular)
            } else {
                ProgressView()
                    .progressViewStyle(.linear)
                    .controlSize(isCompact ? .small : .regular)
            }

            HStack {
                Text(hasTotal
                    ? TroveL10n.f("ai.task.scanned_n_of_m", fallback: "已扫描 %@ / %@ 项", TroveFormat.count(face.scannedCount), TroveFormat.count(total))
                    : TroveL10n.t("ai.task.preparing_scan", fallback: "正在准备扫描…"))
                    .font((isCompact ? Font.caption2 : Font.caption).monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer()
                if hasTotal {
                    Text("\(pct)%")
                        .font((isCompact ? Font.caption2 : Font.caption).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var ocrTaskRow: some View {
        let total = vision.ocrTotalCandidates
        let hasTotal = total > 0
        let pct = Int((vision.ocrProgress * 100).rounded())

        return VStack(alignment: .leading, spacing: isCompact ? 5 : 7) {
            HStack(alignment: .center, spacing: 6) {
                Image(systemName: "text.viewfinder")
                    .font(.system(size: isCompact ? 13 : 14, weight: .medium))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(Color.accentColor)
                    .frame(width: isCompact ? 16 : 18)

                Text(TroveL10n.t("ai.task.ocr_running", fallback: "正在识别图内文字"))
                    .font(isCompact ? .caption.weight(.medium) : .subheadline.weight(.medium))
                    .lineLimit(1)

                Spacer(minLength: 6)

                Button(TroveL10n.t("intelligence.popover.btn.pause", fallback: "暂停")) {
                    vision.cancelOCR()
                }
                .buttonStyle(.bordered)
                .controlSize(isCompact ? .mini : .small)
                .help(TroveL10n.t("ai.task.ocr_pause_help", fallback: "暂停并保存已识别的文字"))
                .accessibilityLabel(TroveL10n.t("ai.task.ocr_pause_a11y", fallback: "暂停文字识别"))
            }

            if hasTotal {
                ProgressView(value: min(1.0, max(0.0, vision.ocrProgress)))
                    .progressViewStyle(.linear)
                    .controlSize(isCompact ? .small : .regular)
            } else {
                ProgressView()
                    .progressViewStyle(.linear)
                    .controlSize(isCompact ? .small : .regular)
            }

            HStack {
                Text(hasTotal
                    ? TroveL10n.f("ai.task.processed_n_of_m", fallback: "已处理 %@ / %@ 项", TroveFormat.count(vision.ocrProcessedCount), TroveFormat.count(total))
                    : TroveL10n.t("ai.task.preparing_scan", fallback: "正在准备扫描…"))
                    .font((isCompact ? Font.caption2 : Font.caption).monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer()
                if hasTotal {
                    Text("\(pct)%")
                        .font((isCompact ? Font.caption2 : Font.caption).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var visionTaskRow: some View {
        let total = vision.visionTotalCandidates
        let hasTotal = total > 0
        let pct = Int((vision.visionProgress * 100).rounded())

        return VStack(alignment: .leading, spacing: isCompact ? 5 : 7) {
            HStack(alignment: .center, spacing: 6) {
                Image(systemName: "eye")
                    .font(.system(size: isCompact ? 13 : 14, weight: .medium))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(Color.accentColor)
                    .frame(width: isCompact ? 16 : 18)

                Text(TroveL10n.t("ai.task.vision_building", fallback: "正在构建离线视觉特征"))
                    .font(isCompact ? .caption.weight(.medium) : .subheadline.weight(.medium))
                    .lineLimit(1)

                Spacer(minLength: 6)

                Button(TroveL10n.t("intelligence.popover.btn.pause", fallback: "暂停")) {
                    vision.cancelFeaturePrints()
                }
                .buttonStyle(.bordered)
                .controlSize(isCompact ? .mini : .small)
                .help(TroveL10n.t("ai.task.vision_pause_help", fallback: "暂停并保存已构建的特征"))
                .accessibilityLabel(TroveL10n.t("ai.task.vision_pause_a11y", fallback: "暂停离线视觉特征构建"))
            }

            if hasTotal {
                ProgressView(value: min(1.0, max(0.0, vision.visionProgress)))
                    .progressViewStyle(.linear)
                    .controlSize(isCompact ? .small : .regular)
            } else {
                ProgressView()
                    .progressViewStyle(.linear)
                    .controlSize(isCompact ? .small : .regular)
            }

            HStack {
                Text(hasTotal
                    ? TroveL10n.f("ai.task.processed_n_of_m", fallback: "已处理 %@ / %@ 项", TroveFormat.count(vision.visionProcessedCount), TroveFormat.count(total))
                    : TroveL10n.t("ai.task.preparing_build", fallback: "正在准备构建…"))
                    .font((isCompact ? Font.caption2 : Font.caption).monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer()
                if hasTotal {
                    Text("\(pct)%")
                        .font((isCompact ? Font.caption2 : Font.caption).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var cullingTaskRow: some View {
        let total = culling.totalCandidates
        let hasTotal = total > 0
        let pct = Int((culling.progress * 100).rounded())

        return VStack(alignment: .leading, spacing: isCompact ? 5 : 7) {
            HStack(alignment: .center, spacing: 6) {
                Image(systemName: "wand.and.stars")
                    .font(.system(size: isCompact ? 13 : 14, weight: .medium))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(Color.accentColor)
                    .frame(width: isCompact ? 16 : 18)

                Text(TroveL10n.t("ai.task.culling_running", fallback: "正在执行 AI 辅助审片"))
                    .font(isCompact ? .caption.weight(.medium) : .subheadline.weight(.medium))
                    .lineLimit(1)

                Spacer(minLength: 6)

                Button(TroveL10n.t("intelligence.popover.btn.pause", fallback: "暂停")) {
                    culling.cancelAnalysis()
                }
                .buttonStyle(.bordered)
                .controlSize(isCompact ? .mini : .small)
                .accessibilityLabel(TroveL10n.t("ai.task.culling_pause_a11y", fallback: "暂停 AI 辅助审片"))
            }

            if hasTotal {
                ProgressView(value: min(1.0, max(0.0, culling.progress)))
                    .progressViewStyle(.linear)
                    .controlSize(isCompact ? .small : .regular)
            } else {
                ProgressView()
                    .progressViewStyle(.linear)
                    .controlSize(isCompact ? .small : .regular)
            }

            HStack {
                Text(hasTotal
                    ? TroveL10n.f("ai.task.evaluated_n_of_m", fallback: "已评估 %@ / %@ 项", TroveFormat.count(culling.processedCount), TroveFormat.count(total))
                    : TroveL10n.t("intelligence.popover.cull.running", fallback: "正在分析美学与清晰度…"))
                    .font((isCompact ? Font.caption2 : Font.caption).monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer()
                if hasTotal {
                    Text("\(pct)%")
                        .font((isCompact ? Font.caption2 : Font.caption).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var vlmTaskRow: some View {
        let total = vlm.enrichTotal
        let hasTotal = total > 0
        let pct = Int((vlm.enrichProgress * 100).rounded())

        return VStack(alignment: .leading, spacing: isCompact ? 5 : 7) {
            HStack(alignment: .center, spacing: 6) {
                Image(systemName: "brain.head.profile")
                    .font(.system(size: isCompact ? 13 : 14, weight: .medium))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(Color.accentColor)
                    .frame(width: isCompact ? 16 : 18)

                Text(TroveL10n.t("ai.task.vlm_running", fallback: "正在本地理解画面语义"))
                    .font(isCompact ? .caption.weight(.medium) : .subheadline.weight(.medium))
                    .lineLimit(1)

                Spacer(minLength: 6)

                Button(TroveL10n.t("intelligence.popover.btn.pause", fallback: "暂停")) {
                    vlm.cancelEnrichment()
                }
                .buttonStyle(.bordered)
                .controlSize(isCompact ? .mini : .small)
                .accessibilityLabel(TroveL10n.t("ai.task.vlm_pause_a11y", fallback: "暂停本地视觉理解"))
            }

            ProgressView(value: min(1.0, max(0.0, vlm.enrichProgress)))
                .progressViewStyle(.linear)
                .controlSize(isCompact ? .small : .regular)

            HStack {
                Text(hasTotal
                    ? TroveL10n.f("ai.task.understood_n_of_m", fallback: "已理解 %@ / %@ 项", TroveFormat.count(vlm.enrichProcessed), TroveFormat.count(total))
                    : TroveL10n.t("ai.task.vlm_connecting", fallback: "正在连接本机视觉模型…"))
                    .font((isCompact ? Font.caption2 : Font.caption).monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer()
                if hasTotal {
                    Text("\(pct)%")
                        .font((isCompact ? Font.caption2 : Font.caption).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
        }
    }
}
