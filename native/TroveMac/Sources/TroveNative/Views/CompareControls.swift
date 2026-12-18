import AppKit
import SwiftUI

// MARK: - Isolated Master Video Transport Bar Leaf Views (30Hz Clock Isolation)

struct VideoCompareMasterTransportBar: View {
    @ObservedObject var videoCompare: SyncedVideoCompareController

    var body: some View {
        HStack(spacing: 8) {
            // Play / Pause (Space)
            Button {
                videoCompare.togglePlayPause()
            } label: {
                Image(systemName: videoCompare.isPlaying ? "pause.fill" : "play.fill")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.white)
                    .frame(width: 28, height: 24)
                    .background(Color.accentColor, in: Circle())
            }
            .buttonStyle(TroveRestrainedPressButtonStyle())
            .help(TroveL10n.t("compare.video.play_pause", fallback: "全部视频同步播放 / 暂停 (Space)"))
            .accessibilityLabel(
                videoCompare.isPlaying
                    ? TroveL10n.t("compare.s2.video.pause_a11y", fallback: "暂停同步播放")
                    : TroveL10n.t("compare.s2.video.play_a11y", fallback: "同步播放")
            )

            // Frame-Step Back (,) & Forward (.)
            HStack(spacing: 3) {
                Button {
                    videoCompare.stepFrames(delta: -1)
                } label: {
                    Image(systemName: "backward.frame.fill")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(width: 24, height: 22)
                        .background(TroveGlassTokens.darkStageSurfaceFill, in: Circle())
                }
                .buttonStyle(TroveRestrainedPressButtonStyle())
                .help(TroveL10n.t("compare.video.step_back", fallback: "全部同步后退 1 帧 (,)"))
                .accessibilityLabel(TroveL10n.t("compare.s2.video.step_back_a11y", fallback: "后退 1 帧"))

                Button {
                    videoCompare.stepFrames(delta: 1)
                } label: {
                    Image(systemName: "forward.frame.fill")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(width: 24, height: 22)
                        .background(TroveGlassTokens.darkStageSurfaceFill, in: Circle())
                }
                .buttonStyle(TroveRestrainedPressButtonStyle())
                .help(TroveL10n.t("compare.video.step_forward", fallback: "全部同步前进 1 帧 (.)"))
                .accessibilityLabel(TroveL10n.t("compare.s2.video.step_forward_a11y", fallback: "前进 1 帧"))
            }

            // 30Hz timeline scrubber + timecode isolated inside its own leaf view
            VideoCompareClockScrubberView(
                clock: videoCompare.clock,
                masterDurationSeconds: videoCompare.masterDurationSeconds,
                syncMode: videoCompare.syncMode,
                onSeek: { nextSec in
                    videoCompare.seekMaster(toSeconds: nextSec, exact: false)
                },
                onBeginScrub: {
                    videoCompare.beginScrub()
                },
                onEndScrub: { sec in
                    videoCompare.endScrub(atSeconds: sec)
                }
            )

            Divider().frame(height: 14).overlay(TroveGlassTokens.stageDivider)

            // Speed Presets (0.25x / 0.5x / 1x / 2x)
            HStack(spacing: 3) {
                ForEach(SyncedVideoCompareController.speedPresets, id: \.self) { spd in
                    let active = abs(videoCompare.playbackSpeed - spd) < 0.01
                    Button {
                        videoCompare.setPlaybackSpeed(spd)
                    } label: {
                        Text(spd == 1.0 ? "1×" : (spd == 0.25 ? "0.25×" : String(format: "%.1f×", spd)))
                            .font(.system(size: 10, weight: active ? .bold : .medium, design: .monospaced))
                            .foregroundStyle(active ? .white : .secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(active ? Color.accentColor.opacity(0.85) : TroveGlassTokens.darkStageSurfaceFill, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }

            // Loop Toggle (L)
            Button {
                videoCompare.isLooping.toggle()
            } label: {
                Image(systemName: "repeat")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(videoCompare.isLooping ? Color.accentColor : Color.secondary)
                    .frame(width: 24, height: 22)
                    .background(videoCompare.isLooping ? Color.accentColor.opacity(0.20) : TroveGlassTokens.darkStageSurfaceFill, in: Circle())
            }
            .buttonStyle(.plain)
            .help(TroveL10n.t("compare.video.loop_toggle", fallback: "循环播放 (L)"))
            .accessibilityLabel(TroveL10n.t("compare.s2.video.loop_a11y", fallback: "切换循环播放"))

            // Sync Mode Toggle (Absolute Time vs Normalized Progress %)
            Picker("", selection: Binding(
                get: { videoCompare.syncMode },
                set: { videoCompare.setSyncMode($0) }
            )) {
                ForEach(VideoCompareSyncMode.allCases) { mode in
                    Text(mode.label).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .controlSize(.small)
            .frame(width: 148)
            .help(TroveL10n.t("compare.video.sync_mode_help", fallback: "绝对时间对齐 vs 归一化进度 % 对齐（适合不同长度 AI 视频 Take 对比）"))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .troveDarkStageGlassCard(cornerRadius: 11, interactive: false)
    }
}

struct VideoCompareClockScrubberView: View {
    @ObservedObject var clock: SyncedVideoClockState
    let masterDurationSeconds: Double
    let syncMode: VideoCompareSyncMode
    let onSeek: (Double) -> Void
    let onBeginScrub: () -> Void
    let onEndScrub: (Double) -> Void

    var body: some View {
        let dur = max(0.01, masterDurationSeconds)
        HStack(spacing: 8) {
            Slider(
                value: Binding(
                    get: { min(dur, max(0, clock.masterTimeSeconds)) },
                    set: { nextSec in
                        onSeek(nextSec)
                    }
                ),
                in: 0...dur,
                onEditingChanged: { editing in
                    if editing {
                        onBeginScrub()
                    } else {
                        onEndScrub(clock.masterTimeSeconds)
                    }
                }
            )
            .controlSize(.small)
            .frame(minWidth: 140)

            Text(
                syncMode == .normalizedProgress
                    ? String(
                        format: "%3d%% · %@ / %@",
                        Int((clock.masterProgress * 100.0).rounded()),
                        TroveViewFormatters.preciseTime(clock.masterTimeSeconds),
                        TroveViewFormatters.preciseTime(masterDurationSeconds)
                    )
                    : "\(TroveViewFormatters.preciseTime(clock.masterTimeSeconds)) / \(TroveViewFormatters.preciseTime(masterDurationSeconds))"
            )
            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
            .foregroundStyle(.secondary)
            .frame(minWidth: 112, alignment: .trailing)
        }
    }
}

struct CompareSplitDividerHandle: View {
    @ObservedObject var controller: MetalMediaStageController
    let width: CGFloat
    let height: CGFloat
    var isInteractive: Bool = true
    @Binding var splitWipePosition: CGFloat

    var body: some View {
        let rawPos = isInteractive ? splitWipePosition : CGFloat(controller.splitPosition)
        let pos = max(0.02, min(0.98, rawPos))
        let dividerX = width * pos
        let handle = ZStack {
            Rectangle()
                .fill(Color.white.opacity(0.9))
                .frame(width: 2, height: height)
                .shadow(color: .black.opacity(0.7), radius: 3)

            Image(systemName: "arrow.left.and.right")
                .font(.caption2.weight(.bold))
                .foregroundStyle(.primary)
                .frame(width: 30, height: 30)
                .troveDarkStageGlassPill(interactive: isInteractive)
                .shadow(color: .black.opacity(0.28), radius: 5, y: 2)
        }
        .frame(width: 36, height: height)
        .position(x: dividerX, y: height * 0.5)
        .accessibilityLabel(TroveL10n.t("compare.s2.split_slider.a11y", fallback: "分屏卷帘滑块"))
        .accessibilityValue("\(Int(pos * 100))%")

        if isInteractive {
            handle
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { val in
                            let frac = min(0.98, max(0.02, val.location.x / max(1, width)))
                            splitWipePosition = frac
                            controller.splitPosition = Float(frac)
                        }
                )
        } else {
            // Single-authority drag handled directly by MetalMediaStageNSView.mouseDown/mouseDragged.
            handle.allowsHitTesting(false)
        }
    }
}

/// Unified triage status badge matching the bottom action strip's `✓ 精选 P` / `× 淘汰 X` visual language.
struct CompareTriageStatusCapsule: View {
    let triage: TriageFlag

    var body: some View {
        let isPick = (triage == .pick)
        Label(
            isPick
                ? TroveL10n.t("compare.s2.triage.pick_btn", fallback: "精选 P")
                : TroveL10n.t("compare.s2.triage.reject_btn", fallback: "淘汰 X"),
            systemImage: isPick ? "checkmark.circle.fill" : "xmark.circle.fill"
        )
        .font(.system(size: 10.5, weight: .semibold))
        .lineLimit(1)
        .fixedSize(horizontal: true, vertical: false)
        .foregroundStyle(.white)
        .padding(.horizontal, 7)
        .padding(.vertical, 2)
        .background(
            (isPick ? Color.green : Color.red).opacity(0.84),
            in: Capsule()
        )
        .overlay(
            Capsule()
                .strokeBorder(
                    (isPick ? Color.green : Color.red).opacity(0.95),
                    lineWidth: 0.6
                )
                .allowsHitTesting(false)
        )
    }
}

/// Interactive switcher for Metal GPU pixel difference metrics (CIEDE2000 ΔE00 vs RGB Abs ×3).
struct CompareDifferenceMetricControl: View {
    @ObservedObject var controller: MetalMediaStageController

    var body: some View {
        HStack(spacing: 4) {
            ForEach(StageDifferenceMetric.allCases) { metric in
                let isSelected = controller.differenceMetric == metric
                Button {
                    controller.differenceMetric = metric
                    controller.stageView?.syncFromController()
                } label: {
                    Text(metric.shortLabel)
                        .font(.caption.weight(isSelected ? .semibold : .medium))
                        .foregroundStyle(isSelected ? Color.white : Color.primary)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(
                            isSelected ? Color.accentColor.opacity(0.86) : Color.clear,
                            in: Capsule()
                        )
                }
                .buttonStyle(.plain)
            }
            Text("⇧D")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .padding(.trailing, 4)
        }
        .padding(3)
        .troveDarkStageGlassPill(interactive: true)
        .help(TroveL10n.t("compare.diff.metric_help", fallback: "切换像素差异计算模型：CIEDE2000 ΔE00 感知色差热图或 RGB 绝对差 ×3 (⇧D)"))
    }
}
