import AppKit
import CoreGraphics
import SwiftUI

/// Liquid Glass 4×3 / 4×4 video contact-sheet storyboard modal.
///
/// Displays 12 frames (`< 3m`) or 16 frames (`>= 3m`) sampled evenly across `5% ... 95%`
/// (skipping black frame 0), backed by `VideoContactPeekCache` (`<= 24 MiB` bounded LRU).
/// Clicking any frame dismisses the sheet and jumps directly to that timestamp.
struct VideoContactPeekSheet: View {
    let itemId: String
    let title: String
    let filePath: String
    let fallbackDuration: Double
    let fallbackWidth: Int
    let fallbackHeight: Int
    let onSelectTimestamp: (Double) -> Void
    var onDownloadCloudFile: (() -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    @ViewState private var frames: [ContactPeekFrame] = []
    @ViewState private var metadata: ContactPeekMetadata = .empty
    @ViewState private var isLoading: Bool = true
    @ViewState private var isDataless: Bool = false
    @ViewState private var isMissing: Bool = false
    @ViewState private var hoveredSlotId: Int? = nil

    init(
        itemId: String,
        title: String,
        filePath: String,
        fallbackDuration: Double = 0,
        fallbackWidth: Int = 0,
        fallbackHeight: Int = 0,
        onSelectTimestamp: @escaping (Double) -> Void,
        onDownloadCloudFile: (() -> Void)? = nil
    ) {
        self.itemId = itemId
        self.title = title
        self.filePath = filePath
        self.fallbackDuration = fallbackDuration
        self.fallbackWidth = fallbackWidth
        self.fallbackHeight = fallbackHeight
        self.onSelectTimestamp = onSelectTimestamp
        self.onDownloadCloudFile = onDownloadCloudFile
    }

    private var effectiveDuration: Double {
        metadata.durationSeconds > 0 ? metadata.durationSeconds : fallbackDuration
    }

    private var effectiveWidth: Int {
        metadata.width > 0 ? metadata.width : fallbackWidth
    }

    private var effectiveHeight: Int {
        metadata.height > 0 ? metadata.height : fallbackHeight
    }

    private var targetSlotCount: Int {
        VideoContactPeekCache.targetFrameCount(forDuration: effectiveDuration)
    }

    private var isPortraitVideo: Bool {
        effectiveHeight > effectiveWidth && effectiveWidth > 0
    }

    private var gridColumns: [GridItem] {
        Array(repeating: GridItem(.flexible(minimum: 150), spacing: 10), count: 4)
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()
            contentBody
            Divider()
            footerBar
        }
        .frame(
            minWidth: 740,
            idealWidth: 840,
            maxWidth: 980,
            minHeight: targetSlotCount > 12 ? 580 : 490,
            idealHeight: targetSlotCount > 12 ? 640 : 530
        )
        .task(id: filePath) {
            await loadStoryboard()
        }
    }

    // MARK: - Header

    private var headerBar: some View {
        HStack(spacing: 12) {
            Image(systemName: "square.grid.3x3.topleft.filled")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(Color.accentColor)
                .symbolRenderingMode(.hierarchical)

            VStack(alignment: .leading, spacing: 4) {
                Text(title.isEmpty ? URL(fileURLWithPath: filePath).lastPathComponent : title)
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.middle)

                HStack(spacing: 6) {
                    if effectiveDuration > 0 {
                        AIStatusBadge(TroveFormat.duration(effectiveDuration), style: .accent)
                    }
                    if effectiveWidth > 0 && effectiveHeight > 0 {
                        AIStatusBadge("\(effectiveWidth) × \(effectiveHeight)", style: .neutral)
                    }
                    if metadata.fps > 0 {
                        let fpsText: String = {
                            let rounded = metadata.fps.rounded()
                            return abs(metadata.fps - rounded) < 0.05
                                ? "\(Int(rounded)) fps"
                                : String(format: "%.2f fps", metadata.fps)
                        }()
                        AIStatusBadge(fpsText, style: .neutral)
                    }
                    if let codec = metadata.codec, !codec.isEmpty {
                        AIStatusBadge(codec, style: .neutral)
                    }
                    if metadata.isHDR {
                        AIStatusBadge("HDR", style: .active)
                    }
                    if isLoading && !isDataless && !isMissing {
                        HStack(spacing: 4) {
                            ProgressView()
                                .controlSize(.mini)
                            Text(TroveL10n.f("video.peek.progress", fallback: "正在提取 %d / %d 帧…", frames.count, targetSlotCount))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }

            Spacer(minLength: 8)

            Button(TroveL10n.t("common.done", fallback: "完成")) {
                dismiss()
            }
            .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    // MARK: - Body

    @ViewBuilder
    private var contentBody: some View {
        if isDataless {
            TroveEmptyStateView {
                Label(
                    TroveL10n.t("video.peek.dataless.title", fallback: "视频仅保存在 iCloud 云端"),
                    systemImage: "icloud.and.arrow.down"
                )
            } description: {
                Text(TroveL10n.t(
                    "video.peek.dataless.desc",
                    fallback: "为避免后台触发大体积云端下载流量，接触表预览仅在原文件已下载至本地后生成。"
                ))
            } actions: {
                if let onDownloadCloudFile {
                    Button(TroveL10n.t("icloud.action.download_original", fallback: "下载原文件")) {
                        dismiss()
                        onDownloadCloudFile()
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if isMissing {
            TroveEmptyStateView {
                Label(
                    TroveL10n.t("video.peek.missing.title", fallback: "无法读取视频原文件"),
                    systemImage: "exclamationmark.triangle"
                )
            } description: {
                Text(TroveL10n.t(
                    "video.peek.missing.desc",
                    fallback: "原始视频文件缺失、已被移动或所在外置卷当前离线。"
                ))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if !isLoading && frames.isEmpty {
            TroveEmptyStateView {
                Label(
                    TroveL10n.t("video.peek.decode_failed.title", fallback: "无法生成视频接触表"),
                    systemImage: "film"
                )
            } description: {
                Text(TroveL10n.t(
                    "video.peek.decode_failed.desc",
                    fallback: "当前视频容器或编码暂不支持快速抽帧预览，可在灯箱或外部播放器中查看。"
                ))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            let framesBySlot = Dictionary(uniqueKeysWithValues: frames.map { ($0.id, $0) })
            let sampleTimes = VideoContactPeekCache.sampleTimestamps(
                durationSeconds: effectiveDuration,
                count: targetSlotCount
            )

            ScrollView {
                LazyVGrid(columns: gridColumns, spacing: 10) {
                    ForEach(0..<targetSlotCount, id: \.self) { slotIdx in
                        if let frame = framesBySlot[slotIdx] {
                            frameTile(frame)
                        } else {
                            let placeholderTime = slotIdx < sampleTimes.count ? sampleTimes[slotIdx] : nil
                            skeletonTile(slotIdx: slotIdx, estimatedTime: placeholderTime)
                        }
                    }
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 16)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func frameTile(_ frame: ContactPeekFrame) -> some View {
        let isHovered = hoveredSlotId == frame.id
        let tileShape = RoundedRectangle(cornerRadius: TroveGlassTokens.thumbRadius, style: .continuous)
        let timeLabel = TroveFormat.duration(frame.timeSeconds)

        return Button {
            onSelectTimestamp(frame.timeSeconds)
            dismiss()
        } label: {
            ZStack {
                (colorScheme == .dark ? Color.black.opacity(0.45) : Color.black.opacity(0.08))

                Group {
                    if isPortraitVideo {
                        Image(decorative: frame.image, scale: 1.0, orientation: .up)
                            .resizable()
                            .scaledToFit()
                    } else {
                        Image(decorative: frame.image, scale: 1.0, orientation: .up)
                            .resizable()
                            .scaledToFill()
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .aspectRatio(16.0 / 9.0, contentMode: .fit)
            .clipShape(tileShape)
            .overlay(alignment: .bottomTrailing) {
                HStack(spacing: 4) {
                    if isHovered {
                        Image(systemName: "play.fill")
                            .font(.system(size: 8, weight: .semibold))
                    }
                    Text(timeLabel)
                        .font(.caption2.monospacedDigit().weight(.semibold))
                }
                .foregroundStyle(Color.white)
                .padding(.horizontal, 6)
                .padding(.vertical, 2.5)
                .background(
                    Capsule(style: .continuous)
                        .fill(isHovered ? Color.accentColor.opacity(0.92) : Color.black.opacity(0.68))
                )
                .padding(6)
            }
            .overlay(
                tileShape.strokeBorder(
                    isHovered ? Color.accentColor : Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.10),
                    lineWidth: isHovered ? 1.5 : 0.6
                )
            )
            .contentShape(tileShape)
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            if hovering {
                hoveredSlotId = frame.id
            } else if hoveredSlotId == frame.id {
                hoveredSlotId = nil
            }
        }
        .help(TroveL10n.f("video.peek.jump_hint", fallback: "点按跳转至 %@", timeLabel))
        .accessibilityLabel(TroveL10n.f("video.peek.frame_a11y", fallback: "画面 #%d，时间点 %@", frame.id + 1, timeLabel))
        .accessibilityHint(TroveL10n.t("video.peek.frame_a11y_hint", fallback: "点按在灯箱中跳转至此时间点"))
    }

    private func skeletonTile(slotIdx: Int, estimatedTime: Double?) -> some View {
        let tileShape = RoundedRectangle(cornerRadius: TroveGlassTokens.thumbRadius, style: .continuous)
        return ZStack {
            TroveGlassTokens.recessedWellFill
            if isLoading {
                Image(systemName: "film")
                    .font(.system(size: 16, weight: .regular))
                    .foregroundStyle(.quaternary)
            }
        }
        .aspectRatio(16.0 / 9.0, contentMode: .fit)
        .clipShape(tileShape)
        .overlay(alignment: .bottomTrailing) {
            if let estimatedTime, estimatedTime > 0 {
                Text(TroveFormat.duration(estimatedTime))
                    .font(.caption2.monospacedDigit().weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(TroveGlassTokens.controlSurfaceFill, in: Capsule(style: .continuous))
                    .padding(6)
            }
        }
        .overlay(
            tileShape.strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.5)
        )
        .accessibilityHidden(true)
    }

    // MARK: - Footer

    private var footerBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "cursorarrow.click")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(TroveL10n.t("video.peek.footer_hint", fallback: "点按任意关键画面可直接跳转至灯箱对应时间点"))
                .font(.caption)
                .foregroundStyle(.secondary)

            Spacer(minLength: 8)

            Text(TroveL10n.f("video.peek.sampling_note", fallback: "%d 帧 · 5%% – 95%% 均匀采样", targetSlotCount))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
    }

    // MARK: - Async Loader

    @MainActor
    private func loadStoryboard() async {
        frames = []
        metadata = .empty
        isDataless = false
        isMissing = false
        isLoading = true

        if let cached = await VideoContactPeekCache.shared.cachedResult(for: filePath) {
            guard !Task.isCancelled else { return }
            metadata = cached.metadata
            frames = cached.frames
            isDataless = cached.isDataless
            isMissing = cached.isMissing
            isLoading = false
            return
        }

        let result = await VideoContactPeekCache.shared.generateStoryboard(path: filePath) { partialFrames, partialMeta in
            Task { @MainActor in
                self.metadata = partialMeta
                self.frames = partialFrames
            }
        }
        guard !Task.isCancelled else { return }
        metadata = result.metadata
        frames = result.frames
        isDataless = result.isDataless
        isMissing = result.isMissing
        isLoading = false
    }
}
