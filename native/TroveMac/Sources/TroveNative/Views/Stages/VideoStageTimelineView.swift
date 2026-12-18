import Foundation
import SwiftUI

// MARK: - Video Timecode Display Mode

enum VideoTimecodeDisplayMode: String, CaseIterable, Identifiable, Sendable {
    case smpte = "smpte"
    case frames = "frames"
    case milliseconds = "ms"

    var id: String { rawValue }

    var next: VideoTimecodeDisplayMode {
        switch self {
        case .smpte: return .frames
        case .frames: return .milliseconds
        case .milliseconds: return .smpte
        }
    }

    var shortLabel: String {
        switch self {
        case .smpte: return "TC"
        case .frames: return "FRM"
        case .milliseconds: return "MS"
        }
    }

    func format(seconds: Double, duration: Double, fps: Double) -> String {
        let safeSec = (seconds.isFinite && seconds >= 0) ? seconds : 0.0
        let safeDur = (duration.isFinite && duration > 0) ? duration : 0.0
        let safeFPS = max(1.0, fps.isFinite ? fps : 30.0)
        switch self {
        case .smpte:
            let cur = VideoOutboundExporter.formatSMPTE(seconds: safeSec, fps: safeFPS)
            let tot = VideoOutboundExporter.formatSMPTE(seconds: safeDur, fps: safeFPS)
            return "\(cur) / \(tot)"
        case .frames:
            let curF = max(0, Int((safeSec * safeFPS).rounded()))
            let totF = max(0, Int((safeDur * safeFPS).rounded()))
            return "#\(curF) / \(totF)f"
        case .milliseconds:
            let curMs = max(0, Int((safeSec * 1000.0).rounded()))
            let totMs = max(0, Int((safeDur * 1000.0).rounded()))
            return "\(curMs) / \(totMs) ms"
        }
    }

    func formatSingle(seconds: Double, fps: Double) -> String {
        let safeSec = (seconds.isFinite && seconds >= 0) ? seconds : 0.0
        let safeFPS = max(1.0, fps.isFinite ? fps : 30.0)
        switch self {
        case .smpte:
            return VideoOutboundExporter.formatSMPTE(seconds: safeSec, fps: safeFPS)
        case .frames:
            return "#\(max(0, Int((safeSec * safeFPS).rounded())))f"
        case .milliseconds:
            return "\(max(0, Int((safeSec * 1000.0).rounded()))) ms"
        }
    }
}

// MARK: - Multi-Track Semantic / Dialogue / Bookmark Hotspots

enum VideoTimelineHotspotLane: String, CaseIterable, Identifiable, Sendable {
    case keyframeSemantic
    case dialogueTimecode
    case bookmark

    var id: String { rawValue }

    var label: String {
        switch self {
        case .keyframeSemantic: return TroveL10n.t("video.timeline.lane.keyframes", fallback: "关键帧语义")
        case .dialogueTimecode: return TroveL10n.t("video.timeline.lane.dialogue", fallback: "台词时间码")
        case .bookmark: return TroveL10n.t("video.timeline.lane.bookmarks", fallback: "书签")
        }
    }

    var systemImage: String {
        switch self {
        case .keyframeSemantic: return "sparkles.tv"
        case .dialogueTimecode: return "captions.bubble"
        case .bookmark: return "bookmark.fill"
        }
    }

    var tintColor: Color {
        switch self {
        case .keyframeSemantic: return .cyan
        case .dialogueTimecode: return .mint
        case .bookmark: return .orange
        }
    }

    var reelColorName: String {
        switch self {
        case .keyframeSemantic: return "cyan"
        case .dialogueTimecode: return "green"
        case .bookmark: return "orange"
        }
    }
}

struct VideoTimelineHotspot: Identifiable, Equatable, Sendable {
    let id: String
    let lane: VideoTimelineHotspotLane
    let startSeconds: Double
    let endSeconds: Double
    let label: String
    let detail: String
    let colorName: String

    var durationSeconds: Double {
        max(0.5, endSeconds - startSeconds)
    }

    func matches(query: String) -> Bool {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let tokens = trimmed.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        guard !tokens.isEmpty else { return false }
        let haystack = "\(label) \(detail)".lowercased()
        return tokens.allSatisfy { haystack.contains($0) }
    }
}

// MARK: - Unified Interactive Audio-Waveform Video Scrubber Timeline

/// Unified Pro Video Scrubber replacing the split Metal/AVPlayer controls:
/// - Lazy off-main 180-peak audio waveform via `VideoWaveformExtractor` (graceful clean bar for silent videos)
/// - Multi-track hotspot rails: Keyframe Semantic (`getVideoKeyframes`) / Dialogue Timecode (`asset_text:<id>`) / Bookmarks
/// - Click any hotspot to seek precisely + one-click push single or all hits into `HighlightReelState`
/// - Orange `I..O` A-B range bracket + `Δ ms (Nf)` exact span badge
/// - Clickable Timecode mode pill (`SMPTE HH:MM:SS:FF` / `Frames #N/Total` / `ms`)
/// - Dismissible long-form auto-resume pill (`已续播至 MM:SS · 从头开始`)
struct VideoStageTimelineView: View {
    let itemId: String
    let primaryURL: URL
    @ObservedObject var controller: LightboxVideoController
    @Binding var timecodeMode: VideoTimecodeDisplayMode
    var libHandle: TroveLibraryHandle? = nil
    var itemIdx: UInt32 = 0
    var assetTitle: String = ""
    var searchQuery: String = ""
    var highlightReel: HighlightReelState? = nil
    var onToast: ((String, ToastSeverity) -> Void)? = nil
    var onSelectBookmark: ((LightboxVideoBookmark) -> Void)? = nil

    @ViewState private var waveformPeaks: [Float] = []
    @ViewState private var hasAudioTrack: Bool = true
    @ViewState private var isLoadingWaveform: Bool = false
    @ViewState private var hoverFraction: Double? = nil
    @ViewState private var isScrubbing: Bool = false
    @ViewState private var waveformTask: Task<Void, Never>? = nil

    // Multi-track hotspots state
    @ViewState private var keyframeHotspots: [VideoTimelineHotspot] = []
    @ViewState private var dialogueHotspots: [VideoTimelineHotspot] = []
    @ViewState private var enabledLanes: Set<VideoTimelineHotspotLane> = Set(VideoTimelineHotspotLane.allCases)
    @ViewState private var hotspotFilterText: String = ""
    @ViewState private var showFilterField: Bool = false
    @ViewState private var selectedHotspot: VideoTimelineHotspot? = nil

    private var safeDuration: Double {
        max(0.05, controller.durationSeconds.isFinite ? controller.durationSeconds : 0.05)
    }

    private var playheadFraction: Double {
        guard controller.durationSeconds > 0.01 else { return 0 }
        return max(0.0, min(1.0, controller.currentTimeSeconds / controller.durationSeconds))
    }

    private var bookmarkHotspots: [VideoTimelineHotspot] {
        controller.bookmarks.map { bm in
            let end = max(bm.endTimestampSeconds ?? (bm.timestampSeconds + 3.0), bm.timestampSeconds + 0.8)
            return VideoTimelineHotspot(
                id: "bm_\(bm.id)",
                lane: .bookmark,
                startSeconds: bm.timestampSeconds,
                endSeconds: min(safeDuration, end),
                label: bm.label.isEmpty ? TroveL10n.t("video.timeline.lane.bookmarks", fallback: "书签") : bm.label,
                detail: bm.note,
                colorName: bm.color
            )
        }
    }

    private var activeFilterQuery: String {
        let local = hotspotFilterText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !local.isEmpty { return local }
        return searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var hasAnyHotspots: Bool {
        !keyframeHotspots.isEmpty || !dialogueHotspots.isEmpty || !bookmarkHotspots.isEmpty
    }

    private var allVisibleHotspots: [VideoTimelineHotspot] {
        var out: [VideoTimelineHotspot] = []
        if enabledLanes.contains(.keyframeSemantic) { out.append(contentsOf: keyframeHotspots) }
        if enabledLanes.contains(.dialogueTimecode) { out.append(contentsOf: dialogueHotspots) }
        if enabledLanes.contains(.bookmark) { out.append(contentsOf: bookmarkHotspots) }
        out.sort { $0.startSeconds < $1.startSeconds }
        return out
    }

    private var matchedHotspots: [VideoTimelineHotspot] {
        let q = activeFilterQuery
        if q.isEmpty { return allVisibleHotspots }
        return allVisibleHotspots.filter { $0.matches(query: q) }
    }

    var body: some View {
        VStack(spacing: 4) {
            // Optional long-form resume banner (>= 120s)
            if let resumedSec = controller.resumedFromSeconds {
                HStack(spacing: 8) {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                    Text(
                        TroveL10n.f(
                            "video.resume.banner",
                            fallback: "已自动续播至 %@",
                            TroveFormat.duration(resumedSec)
                        )
                    )
                    .font(.caption2.monospacedDigit().weight(.medium))
                    .foregroundStyle(.primary)

                    Button {
                        controller.restartFromBeginning()
                    } label: {
                        Text(TroveL10n.t("video.resume.restart", fallback: "从头开始 (0:00)"))
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(Color.accentColor)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Color.accentColor.opacity(0.16), in: Capsule())
                    }
                    .buttonStyle(.plain)

                    Spacer(minLength: 4)

                    Button {
                        controller.dismissResumeBanner()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(TroveL10n.t("video.resume.dismiss_help", fallback: "关闭续播提示"))
                    .help(TroveL10n.t("video.resume.dismiss_help", fallback: "关闭续播提示"))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
                .background(TroveGlassTokens.darkStageSurfaceFill, in: Capsule())
                .overlay(Capsule().strokeBorder(TroveGlassTokens.darkStageBorder, lineWidth: 0.5))
            }

            // Main Waveform / Scrubber Track + Clickable Timecode Readout
            HStack(spacing: 10) {
                scrubberCanvas
                    .frame(height: 36)

                VStack(alignment: .trailing, spacing: 2) {
                    Button {
                        timecodeMode = timecodeMode.next
                    } label: {
                        HStack(spacing: 4) {
                            Text(timecodeMode.shortLabel)
                                .font(.system(size: 9, weight: .bold, design: .monospaced))
                                .foregroundStyle(Color.accentColor)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(Color.accentColor.opacity(0.16), in: RoundedRectangle(cornerRadius: 3))
                            Text(
                                timecodeMode.format(
                                    seconds: controller.currentTimeSeconds,
                                    duration: controller.durationSeconds,
                                    fps: Double(controller.nominalFrameRate)
                                )
                            )
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                        }
                    }
                    .buttonStyle(.plain)
                    .help(TroveL10n.t("video.timeline.timecode_cycle_help", fallback: "点按切换时间码格式（SMPTE / 帧号 / 毫秒）"))

                    // Exact I..O delta readout: `Δ 1,240 ms (30f)` when both In & Out are set
                    if let inSec = controller.loopInSeconds,
                       let outSec = controller.loopOutSeconds,
                       outSec > inSec + 0.01
                    {
                        let spanSec = outSec - inSec
                        let spanMs = Int((spanSec * 1000.0).rounded())
                        let spanFrames = max(1, Int((spanSec * Double(max(1.0, controller.nominalFrameRate))).rounded()))
                        Text("Δ \(spanMs) ms (\(spanFrames)f)")
                            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.orange)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    } else if let hoverFrac = hoverFraction, controller.durationSeconds > 0.05 {
                        let hoverSec = hoverFrac * controller.durationSeconds
                        Text(timecodeMode.formatSingle(seconds: hoverSec, fps: Double(controller.nominalFrameRate)))
                            .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .background(TroveGlassTokens.darkStageSurfaceFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(TroveGlassTokens.darkStageBorder, lineWidth: 0.65)
            )

            // Multi-Track Semantic Keyframe / Dialogue Timecode / Bookmark Hotspot Lanes
            if hasAnyHotspots {
                multiTrackHotspotsCard
            }
        }
        .onAppear {
            loadWaveform()
        }
        .troveOnChange(of: primaryURL) { _, _ in
            selectedHotspot = nil
            loadWaveform()
        }
        .task(id: "\(itemId)|\(primaryURL.path)") {
            await loadMultiTrackHotspots()
        }
        .onDisappear {
            waveformTask?.cancel()
            waveformTask = nil
        }
    }

    // MARK: - Multi-Track Hotspots UI

    private var multiTrackHotspotsCard: some View {
        let query = activeFilterQuery
        let hits = matchedHotspots
        let hasQuery = !query.isEmpty

        return VStack(spacing: 5) {
            // Track selector chips + search filter + batch push to HighlightReel
            HStack(spacing: 6) {
                laneToggleChip(.keyframeSemantic, count: keyframeHotspots.count)
                laneToggleChip(.dialogueTimecode, count: dialogueHotspots.count)
                laneToggleChip(.bookmark, count: bookmarkHotspots.count)

                if showFilterField || !hotspotFilterText.isEmpty {
                    TextField(TroveL10n.t("video.timeline.filter_placeholder", fallback: "筛选台词/语义/书签…"), text: $hotspotFilterText)
                        .textFieldStyle(.plain)
                        .font(.caption2)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2.5)
                        .frame(width: 140)
                        .background(Color.primary.opacity(0.08), in: Capsule())
                }

                Button {
                    showFilterField.toggle()
                    if !showFilterField { hotspotFilterText = "" }
                } label: {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle((showFilterField || hasQuery) ? Color.accentColor : Color.secondary)
                }
                .buttonStyle(.plain)
                .help(TroveL10n.t("video.timeline.filter_help", fallback: "按关键词高亮时间轴命中热区"))
                .accessibilityLabel(TroveL10n.t("video.timeline.filter_help", fallback: "按关键词高亮时间轴命中热区"))

                if hasQuery {
                    Text(TroveL10n.f("video.timeline.hits_badge", fallback: "命中 %d", hits.count))
                        .font(.system(size: 9.5, weight: .bold).monospacedDigit())
                        .foregroundStyle(hits.isEmpty ? Color.secondary : Color.yellow)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            (hits.isEmpty ? Color.primary.opacity(0.07) : Color.yellow.opacity(0.18)),
                            in: Capsule()
                        )
                }

                Spacer(minLength: 4)

                if let reel = highlightReel, !hits.isEmpty {
                    Button {
                        pushHotspotsToHighlightReel(hits, reel: reel)
                    } label: {
                        Label(
                            hasQuery
                                ? TroveL10n.f("video.timeline.push_hits_reel", fallback: "全部命中送入连播 (%d)", hits.count)
                                : TroveL10n.f("video.timeline.push_all_reel", fallback: "热区送入高光连播 (%d)", hits.count),
                            systemImage: "sparkles.rectangle.stack"
                        )
                        .font(.system(size: 10, weight: .semibold))
                    }
                    .buttonStyle(.bordered)
                    .tint(.orange)
                    .controlSize(.mini)
                }
            }

            // Stacked horizontal hotspot rails aligned to timeline duration
            VStack(spacing: 3) {
                if enabledLanes.contains(.keyframeSemantic), !keyframeHotspots.isEmpty {
                    hotspotRail(lane: .keyframeSemantic, spots: keyframeHotspots, query: query)
                }
                if enabledLanes.contains(.dialogueTimecode), !dialogueHotspots.isEmpty {
                    hotspotRail(lane: .dialogueTimecode, spots: dialogueHotspots, query: query)
                }
                if enabledLanes.contains(.bookmark), !bookmarkHotspots.isEmpty {
                    hotspotRail(lane: .bookmark, spots: bookmarkHotspots, query: query)
                }
            }

            // Selected hotspot snippet preview + one-click HighlightReel button
            if let spot = selectedHotspot {
                HStack(spacing: 8) {
                    Image(systemName: spot.lane.systemImage)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(spot.lane.tintColor)

                    Text(timecodeMode.formatSingle(seconds: spot.startSeconds, fps: Double(controller.nominalFrameRate)))
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(spot.lane.tintColor)

                    Text(spot.detail.isEmpty ? spot.label : "\(spot.label) · \(spot.detail)")
                        .font(.caption2)
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    Spacer(minLength: 6)

                    if let reel = highlightReel {
                        Button {
                            pushHotspotsToHighlightReel([spot], reel: reel)
                        } label: {
                            Label(TroveL10n.t("video.timeline.send_spot_reel", fallback: "送入高光连播"), systemImage: "play.square.stack.fill")
                                .font(.system(size: 10, weight: .semibold))
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.orange)
                        .controlSize(.mini)
                    }

                    Button {
                        selectedHotspot = nil
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help(TroveL10n.t("video.timeline.close_hotspot", fallback: "关闭热区详情"))
                    .accessibilityLabel(TroveL10n.t("video.timeline.close_hotspot", fallback: "关闭热区详情"))
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(spot.lane.tintColor.opacity(0.11), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(TroveGlassTokens.darkStageSurfaceFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(TroveGlassTokens.darkStageBorder, lineWidth: 0.55)
        )
    }

    private func laneToggleChip(_ lane: VideoTimelineHotspotLane, count: Int) -> some View {
        let on = enabledLanes.contains(lane)
        return Button {
            if on { enabledLanes.remove(lane) } else { enabledLanes.insert(lane) }
        } label: {
            HStack(spacing: 3) {
                Circle()
                    .fill(on ? lane.tintColor : Color.secondary.opacity(0.4))
                    .frame(width: 5.5, height: 5.5)
                Text("\(lane.label) \(count)")
                    .font(.system(size: 9.5, weight: on ? .semibold : .regular).monospacedDigit())
                    .foregroundStyle(on ? Color.primary : Color.secondary)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
                on ? lane.tintColor.opacity(0.14) : Color.primary.opacity(0.05),
                in: Capsule()
            )
        }
        .buttonStyle(.plain)
        .disabled(count == 0)
        .opacity(count == 0 ? 0.45 : 1.0)
    }

    private func hotspotRail(
        lane: VideoTimelineHotspotLane,
        spots: [VideoTimelineHotspot],
        query: String
    ) -> some View {
        let dur = safeDuration
        let hasQuery = !query.isEmpty
        return HStack(spacing: 6) {
            Image(systemName: lane.systemImage)
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(lane.tintColor)
                .frame(width: 14)

            GeometryReader { geo in
                let w = max(1.0, geo.size.width)
                let h = geo.size.height
                ZStack(alignment: .leading) {
                    // Track rail background
                    RoundedRectangle(cornerRadius: 3)
                        .fill(Color.primary.opacity(0.08))
                        .frame(height: 6)

                    // Playhead projection tick
                    Rectangle()
                        .fill(Color.white.opacity(0.55))
                        .frame(width: 1, height: h)
                        .offset(x: max(0, min(w - 1, w * playheadFraction)))
                        .allowsHitTesting(false)

                    // Clickable hotspot spans / pins
                    ForEach(spots) { spot in
                        let x0 = w * max(0.0, min(1.0, spot.startSeconds / dur))
                        let x1 = w * max(0.0, min(1.0, spot.endSeconds / dur))
                        let spanW = max(7.0, min(w - x0, x1 - x0))
                        let isHit = hasQuery && spot.matches(query: query)
                        let isSelected = (selectedHotspot?.id == spot.id)
                        let opacity: Double = {
                            if isSelected || isHit { return 1.0 }
                            if hasQuery { return 0.25 }
                            return 0.78
                        }()
                        let barColor: Color = isHit ? .yellow : lane.tintColor

                        Button {
                            selectedHotspot = spot
                            controller.seek(toSeconds: spot.startSeconds)
                        } label: {
                            RoundedRectangle(cornerRadius: 2.5)
                                .fill(barColor.opacity(opacity))
                                .frame(width: spanW, height: isSelected || isHit ? 10 : 7)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 2.5)
                                        .strokeBorder(Color.white.opacity(isSelected ? 0.95 : 0.0), lineWidth: 1)
                                )
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .offset(x: max(0, min(w - spanW, x0)))
                        .help(
                            "\(timecodeMode.formatSingle(seconds: spot.startSeconds, fps: Double(controller.nominalFrameRate))) · \(spot.label)\(spot.detail.isEmpty ? "" : "\n\(spot.detail)")"
                        )
                    }
                }
            }
            .frame(height: 12)
        }
    }

    private func pushHotspotsToHighlightReel(_ spots: [VideoTimelineHotspot], reel: HighlightReelState) {
        guard !spots.isEmpty else { return }
        let title = assetTitle.isEmpty ? primaryURL.deletingPathExtension().lastPathComponent : assetTitle
        let dur = safeDuration
        var nextQueue = reel.queue
        var firstAddedIndex: Int? = nil

        for spot in spots {
            let start = max(0.0, min(dur, spot.startSeconds))
            let end = max(start + 1.5, min(dur, spot.endSeconds))
            let entryId = "hotspot_\(itemId)_\(spot.id)"
            if let existingIdx = nextQueue.firstIndex(where: {
                $0.id == entryId || ($0.itemId == itemId && abs($0.startSeconds - start) < 0.35)
            }) {
                if firstAddedIndex == nil { firstAddedIndex = existingIdx }
                continue
            }
            let entry = HighlightReelEntry(
                id: entryId,
                itemIdx: Int(itemIdx),
                itemId: itemId,
                title: title,
                startSeconds: start,
                endSeconds: end,
                label: spot.detail.isEmpty ? spot.label : spot.detail,
                color: spot.colorName
            )
            if firstAddedIndex == nil { firstAddedIndex = nextQueue.count }
            nextQueue.append(entry)
        }

        let targetIdx = firstAddedIndex ?? max(0, nextQueue.count - 1)
        reel.start(entries: nextQueue, startAt: targetIdx)
        if let first = spots.first {
            controller.seek(toSeconds: first.startSeconds)
        }
        onToast?(
            TroveL10n.f("video.timeline.toast.pushed_reel", fallback: "已将 %d 个命中片段送入高光连播队列", spots.count),
            .success
        )
    }

    private func loadMultiTrackHotspots() async {
        let aid = itemId
        let path = primaryURL.path
        let lib = libHandle
        let result: (keyframes: [VideoTimelineHotspot], dialogue: [VideoTimelineHotspot]) = await Task.detached(priority: .utility) {
            var kfSpots: [VideoTimelineHotspot] = []
            var dlgSpots: [VideoTimelineHotspot] = []

            if let lib, !aid.isEmpty {
                // 1. Keyframe Semantic Track from `TroveLibraryHandle.getVideoKeyframes(assetId:)`
                if let kfs = lib.getVideoKeyframes(assetId: aid), !kfs.isEmpty {
                    let sorted = kfs.sorted { $0.tsSec < $1.tsSec }
                    for (i, kf) in sorted.enumerated() {
                        let nextTs = (i + 1 < sorted.count) ? sorted[i + 1].tsSec : (kf.tsSec + 2.5)
                        let spanEnd = max(kf.tsSec + 1.0, min(kf.tsSec + 4.0, nextTs))
                        let parsedSummary = Self.extractKeyframeSemanticSummary(extraJson: kf.extraJson)
                        let label = parsedSummary.label.isEmpty
                            ? TroveL10n.f("video.timeline.kf_label", fallback: "关键帧 #%d", kf.frameIdx)
                            : parsedSummary.label
                        kfSpots.append(VideoTimelineHotspot(
                            id: "kf_\(kf.frameIdx)_\(Int((kf.tsSec * 10).rounded()))",
                            lane: .keyframeSemantic,
                            startSeconds: max(0, kf.tsSec),
                            endSeconds: spanEnd,
                            label: label,
                            detail: parsedSummary.detail,
                            colorName: VideoTimelineHotspotLane.keyframeSemantic.reelColorName
                        ))
                    }
                }

                // 2. Timecoded Asset Text Chunks from `workflowGet(section: "asset_text:<id>")`
                if let wf = lib.workflowGet(section: "asset_text:\(aid)") {
                    let dataDict = (wf["data"] as? [String: Any]) ?? wf
                    let chunks = (dataDict["chunks"] as? [[String: Any]]) ?? []
                    for (cIdx, ch) in chunks.enumerated() {
                        let rawText = ((ch["text"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !rawText.isEmpty else { continue }
                        let tsStart = (ch["tsStartSec"] as? NSNumber)?.doubleValue
                            ?? (ch["ts_start_sec"] as? NSNumber)?.doubleValue
                        guard let start = tsStart, start.isFinite, start >= 0 else { continue }
                        let tsEnd = (ch["tsEndSec"] as? NSNumber)?.doubleValue
                            ?? (ch["ts_end_sec"] as? NSNumber)?.doubleValue
                        let end = max(start + 1.2, (tsEnd?.isFinite == true ? tsEnd! : start + 3.0))
                        let kind = ((ch["sourceKind"] as? String) ?? (ch["source_kind"] as? String) ?? "").lowercased()
                        if kind.contains("ocr") || kind.contains("keyframe") || kind.contains("vlm") || kind.contains("vision") {
                            kfSpots.append(VideoTimelineHotspot(
                                id: "at_kf_\(cIdx)_\(Int((start * 10).rounded()))",
                                lane: .keyframeSemantic,
                                startSeconds: start,
                                endSeconds: end,
                                label: kind.uppercased(),
                                detail: rawText,
                                colorName: VideoTimelineHotspotLane.keyframeSemantic.reelColorName
                            ))
                        } else {
                            dlgSpots.append(VideoTimelineHotspot(
                                id: "at_dlg_\(cIdx)_\(Int((start * 10).rounded()))",
                                lane: .dialogueTimecode,
                                startSeconds: start,
                                endSeconds: end,
                                label: TroveL10n.t("video.timeline.lane.dialogue", fallback: "台词"),
                                detail: rawText,
                                colorName: VideoTimelineHotspotLane.dialogueTimecode.reelColorName
                            ))
                        }
                    }
                }
            }

            // 3. Fallback to local cached on-device speech transcription when SQLite `asset_text` has no dialogue chunks
            if dlgSpots.isEmpty,
               let cached = AudioIntelligence.loadCachedAnalysis(assetId: aid, filePath: path),
               !cached.segments.isEmpty
            {
                for (idx, seg) in cached.segments.enumerated() {
                    let text = seg.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty else { continue }
                    dlgSpots.append(VideoTimelineHotspot(
                        id: "ai_dlg_\(idx)_\(Int((seg.startSec * 10).rounded()))",
                        lane: .dialogueTimecode,
                        startSeconds: max(0, seg.startSec),
                        endSeconds: max(seg.startSec + 1.0, seg.endSec),
                        label: TroveL10n.t("video.timeline.lane.dialogue", fallback: "台词"),
                        detail: text,
                        colorName: VideoTimelineHotspotLane.dialogueTimecode.reelColorName
                    ))
                }
            }

            kfSpots.sort { $0.startSeconds < $1.startSeconds }
            dlgSpots.sort { $0.startSeconds < $1.startSeconds }
            return (kfSpots, dlgSpots)
        }.value

        guard !Task.isCancelled else { return }
        keyframeHotspots = result.keyframes
        dialogueHotspots = result.dialogue
    }

    private nonisolated static func extractKeyframeSemanticSummary(extraJson: String?) -> (label: String, detail: String) {
        guard let extraJson, !extraJson.isEmpty,
              let data = extraJson.data(using: .utf8),
              let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return ("", "") }

        let label = (dict["scene"] as? String)
            ?? (dict["label"] as? String)
            ?? (dict["shot_type"] as? String)
            ?? ""
        let caption = (dict["vlm_caption"] as? String)
            ?? (dict["caption"] as? String)
            ?? (dict["summary"] as? String)
            ?? (dict["ocr"] as? String)
            ?? ""
        var tagsText = ""
        if let tags = dict["tags"] as? [String], !tags.isEmpty {
            tagsText = tags.prefix(5).joined(separator: ", ")
        }
        let detail = [caption, tagsText]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
        return (label.trimmingCharacters(in: .whitespacesAndNewlines), detail)
    }

    private var scrubberCanvas: some View {
        GeometryReader { geo in
            let w = max(1.0, geo.size.width)
            let h = max(1.0, geo.size.height)
            let dur = safeDuration

            ZStack(alignment: .leading) {
                // 1. Waveform bars (or sleek clean scrubber track if video is silent)
                Canvas { ctx, size in
                    let cw = size.width
                    let ch = size.height
                    let midY = ch * 0.52
                    let progressX = cw * playheadFraction

                    if !waveformPeaks.isEmpty && hasAudioTrack {
                        let count = waveformPeaks.count
                        let stepW = cw / CGFloat(max(1, count))
                        let barW = max(1.2, stepW * 0.66)
                        let maxBarH = ch * 0.66
                        for i in 0..<count {
                            let amp = CGFloat(max(0.06, min(1.0, waveformPeaks[i])))
                            let bh = max(2.5, maxBarH * amp)
                            let bx = CGFloat(i) * stepW + (stepW - barW) * 0.5
                            let rect = CGRect(x: bx, y: midY - bh * 0.5, width: barW, height: bh)
                            let played = (bx + barW * 0.5) <= progressX
                            let color: Color = played ? Color.accentColor.opacity(0.92) : Color.primary.opacity(0.24)
                            ctx.fill(Path(roundedRect: rect, cornerRadius: 0.8), with: .color(color))
                        }
                    } else {
                        // Clean track rail when silent or waveform still extracting
                        let trackH: CGFloat = 4.0
                        let trackRect = CGRect(x: 0, y: midY - trackH * 0.5, width: cw, height: trackH)
                        ctx.fill(Path(roundedRect: trackRect, cornerRadius: 2.0), with: .color(Color.primary.opacity(0.18)))
                        let fillRect = CGRect(x: 0, y: midY - trackH * 0.5, width: max(0, progressX), height: trackH)
                        ctx.fill(Path(roundedRect: fillRect, cornerRadius: 2.0), with: .color(Color.accentColor.opacity(0.92)))
                    }

                    // 2. Range marker horizontal highlight ribbons
                    for bm in controller.bookmarks where bm.isRange {
                        let x0 = cw * max(0.0, min(1.0, bm.timestampSeconds / dur))
                        let x1 = cw * max(0.0, min(1.0, (bm.endTimestampSeconds ?? bm.timestampSeconds) / dur))
                        let spanRect = CGRect(x: x0, y: 2, width: max(3, x1 - x0), height: 3.5)
                        ctx.fill(
                            Path(roundedRect: spanRect, cornerRadius: 1.5),
                            with: .color(bm.studioColor.swiftUIColor.opacity(0.75))
                        )
                    }

                    // 3. Orange I..O A-B Loop bracket band
                    if let a = controller.loopInSeconds {
                        let ax = cw * max(0.0, min(1.0, a / dur))
                        if let b = controller.loopOutSeconds, b > a + 0.02 {
                            let bx = cw * max(0.0, min(1.0, b / dur))
                            let band = CGRect(x: ax, y: 2, width: max(2, bx - ax), height: ch - 4)
                            ctx.fill(
                                Path(roundedRect: band, cornerRadius: 4),
                                with: .color(Color.orange.opacity(controller.isABLoopEnabled ? 0.22 : 0.11))
                            )
                            ctx.stroke(
                                Path(roundedRect: band, cornerRadius: 4),
                                with: .color(Color.orange.opacity(controller.isABLoopEnabled ? 0.85 : 0.45)),
                                lineWidth: 1.25
                            )
                        } else {
                            let inLine = CGRect(x: ax - 1, y: 2, width: 2, height: ch - 4)
                            ctx.fill(Path(inLine), with: .color(Color.orange.opacity(0.9)))
                        }
                    }

                    // 4. Hover scrub ghost hairline
                    if let hf = hoverFraction {
                        let hx = cw * max(0.0, min(1.0, hf))
                        ctx.fill(
                            Path(CGRect(x: hx - 0.5, y: 2, width: 1.0, height: ch - 4)),
                            with: .color(Color.primary.opacity(0.45))
                        )
                    }

                    // 5. Crisp 2pt playhead needle + top cap
                    let px = max(1, min(cw - 1, progressX))
                    ctx.fill(
                        Path(roundedRect: CGRect(x: px - 1.0, y: 2, width: 2.0, height: ch - 4), cornerRadius: 1.0),
                        with: .color(Color.white)
                    )
                    ctx.fill(
                        Path(ellipseIn: CGRect(x: px - 3.5, y: 0, width: 7.0, height: 7.0)),
                        with: .color(Color.white)
                    )
                }
                .allowsHitTesting(false)

                // 6. Clickable Shot Marker Diamonds along top edge
                ForEach(controller.bookmarks) { bm in
                    let mx = w * max(0.0, min(1.0, bm.timestampSeconds / dur))
                    Button {
                        controller.seek(toSeconds: bm.timestampSeconds)
                        onSelectBookmark?(bm)
                    } label: {
                        Rectangle()
                            .fill(bm.studioColor.swiftUIColor)
                            .frame(width: 7, height: 7)
                            .overlay(Rectangle().strokeBorder(Color.white.opacity(0.85), lineWidth: 0.75))
                            .rotationEffect(.degrees(45))
                            .frame(width: 14, height: 14)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .position(x: max(7, min(w - 7, mx)), y: 8)
                    .help(
                        bm.note.isEmpty
                            ? "\(VideoOutboundExporter.formatSMPTE(seconds: bm.timestampSeconds, fps: Double(controller.nominalFrameRate))) · \(bm.label)"
                            : "\(VideoOutboundExporter.formatSMPTE(seconds: bm.timestampSeconds, fps: Double(controller.nominalFrameRate))) · \(bm.label)\n\(bm.note)"
                    )
                }
            }
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let loc):
                    hoverFraction = max(0.0, min(1.0, Double(loc.x / w)))
                case .ended:
                    if !isScrubbing {
                        hoverFraction = nil
                    }
                }
            }
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { val in
                        isScrubbing = true
                        let frac = max(0.0, min(1.0, Double(val.location.x / w)))
                        hoverFraction = frac
                        if controller.durationSeconds > 0.01 {
                            controller.seek(toSeconds: frac * controller.durationSeconds)
                        }
                    }
                    .onEnded { val in
                        isScrubbing = false
                        let frac = max(0.0, min(1.0, Double(val.location.x / w)))
                        if controller.durationSeconds > 0.01 {
                            controller.seek(toSeconds: frac * controller.durationSeconds)
                        }
                    }
            )
            .frame(width: w, height: h)
        }
    }

    private func loadWaveform() {
        waveformTask?.cancel()
        let key = itemId.isEmpty ? primaryURL.path : itemId
        if let warm = VideoWaveformExtractor.shared.cachedPeaks(for: key), !warm.isEmpty {
            waveformPeaks = warm
            hasAudioTrack = true
            isLoadingWaveform = false
            return
        }
        waveformPeaks = []
        isLoadingWaveform = true
        let targetURL = primaryURL
        waveformTask = Task {
            let res = await VideoWaveformExtractor.shared.extractPeaks(
                itemId: key,
                url: targetURL,
                barCount: VideoWaveformExtractor.defaultBarCount
            )
            guard !Task.isCancelled else { return }
            await MainActor.run {
                self.waveformPeaks = res.peaks
                self.hasAudioTrack = res.hasAudioTrack
                self.isLoadingWaveform = false
            }
        }
    }
}
