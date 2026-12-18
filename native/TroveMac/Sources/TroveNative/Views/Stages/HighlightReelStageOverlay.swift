import AppKit
import AVFoundation
import SwiftUI

// MARK: - Highlight Reel Floating Stage Overlay & Auto-Advance Driver

/// Slim floating glass pill & playback coordinator for Highlight Reel mode inside `MotionVideoStageView`.
/// Observes `HighlightReelState` directly so queue/index/loop changes update immediately without forcing full stage re-renders.
struct HighlightReelStageOverlay: View {
    @ObservedObject var appState: AppState
    @ObservedObject var highlightReel: HighlightReelState
    @ObservedObject var videoController: LightboxVideoController
    let currentItemId: String
    let currentItemIdx: UInt32

    @ViewState private var appliedEntryKey: String = ""
    @ViewState private var lastAdvancedEntryKey: String = ""
    @ViewState private var seekGraceUntilUptime: TimeInterval = 0

    var body: some View {
        Group {
            if highlightReel.isActive, let entry = highlightReel.currentEntry {
                highlightPill(entry: entry)
            }
        }
        .onAppear {
            syncToCurrentEntry(allowCrossItemSwitch: true, forceSeek: false)
        }
        .troveOnChange(of: highlightReel.isActive) { _, active in
            appliedEntryKey = ""
            lastAdvancedEntryKey = ""
            if active {
                syncToCurrentEntry(allowCrossItemSwitch: true, forceSeek: true)
            }
        }
        .troveOnChange(of: highlightReel.currentIndex) { _, _ in
            appliedEntryKey = ""
            lastAdvancedEntryKey = ""
            syncToCurrentEntry(allowCrossItemSwitch: true, forceSeek: true)
        }
        .troveOnChange(of: videoController.currentItemId) { _, _ in
            syncToCurrentEntry(allowCrossItemSwitch: false, forceSeek: false)
        }
        .troveOnChange(of: videoController.currentTimeSeconds) { _, nowSec in
            checkAutoAdvance(currentTime: nowSec)
        }
        .troveOnChange(of: videoController.isPlaying) { _, playing in
            if !playing {
                checkEndOfClipFallback()
            }
        }
    }

    private func highlightPill(entry: HighlightReelEntry) -> some View {
        let trimmedLabel = entry.label.trimmingCharacters(in: .whitespacesAndNewlines)
        let dotColor = VideoBookmarkColor.resolve(entry.color).swiftUIColor
        let rangeText = "\(TroveFormat.duration(entry.startSeconds))–\(TroveFormat.duration(entry.endSeconds))"

        return HStack(spacing: 7) {
            Circle()
                .fill(dotColor)
                .frame(width: 7, height: 7)

            Text(
                TroveL10n.f(
                    "video.reel.pill_progress",
                    fallback: "高光连播 %d/%d",
                    highlightReel.currentIndex + 1,
                    highlightReel.count
                )
            )
            .font(.caption.monospacedDigit().weight(.semibold))
            .foregroundStyle(.primary)
            .fixedSize(horizontal: true, vertical: false)

            if !trimmedLabel.isEmpty {
                Text("· \(trimmedLabel)")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Text(rangeText)
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: true, vertical: false)

            Divider()
                .frame(height: 12)
                .overlay(TroveGlassTokens.stageDivider)

            HStack(spacing: 3) {
                Button {
                    stepPreviousEntry()
                } label: {
                    Image(systemName: "backward.end.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(width: 22, height: 22)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(highlightReel.count <= 1 && !highlightReel.isLooping)
                .help(TroveL10n.t("video.reel.prev", fallback: "上一个高光片段"))
                .accessibilityLabel(TroveL10n.t("video.reel.prev", fallback: "上一个高光片段"))

                Button {
                    advanceToNextEntry()
                } label: {
                    Image(systemName: "forward.end.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(width: 22, height: 22)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help(TroveL10n.t("video.reel.next", fallback: "下一个高光片段"))
                .accessibilityLabel(TroveL10n.t("video.reel.next", fallback: "下一个高光片段"))

                Button {
                    highlightReel.isLooping.toggle()
                } label: {
                    Image(systemName: "repeat")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(highlightReel.isLooping ? Color.accentColor : Color.secondary)
                        .frame(width: 22, height: 22)
                        .background(
                            highlightReel.isLooping ? Color.accentColor.opacity(0.20) : Color.clear,
                            in: Circle()
                        )
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(TroveL10n.t("video.reel.loop", fallback: "循环高光连播"))
                .help(
                    highlightReel.isLooping
                        ? TroveL10n.t("video.reel.loop_on_help", fallback: "高光连播循环：开")
                        : TroveL10n.t("video.reel.loop_off_help", fallback: "高光连播循环：关")
                )

                Button {
                    appState.stopHighlightReel()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help(TroveL10n.t("video.reel.exit", fallback: "退出高光连播"))
                .accessibilityLabel(TroveL10n.t("video.reel.exit", fallback: "退出高光连播"))
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 32)
        .frame(maxWidth: 560)
        .troveDarkStageGlassPill(interactive: false)
    }

    private func entryKey(for entry: HighlightReelEntry) -> String {
        "\(highlightReel.currentIndex):\(entry.id)"
    }

    private func entryMatchesCurrentVideo(_ entry: HighlightReelEntry) -> Bool {
        if !entry.itemId.isEmpty && !currentItemId.isEmpty && entry.itemId == currentItemId {
            return true
        }
        return entry.itemIdx >= 0 && UInt32(entry.itemIdx) == currentItemIdx
    }

    private func syncToCurrentEntry(allowCrossItemSwitch: Bool, forceSeek: Bool) {
        guard highlightReel.isActive, let entry = highlightReel.currentEntry else { return }

        if !entryMatchesCurrentVideo(entry) {
            if allowCrossItemSwitch && entry.itemIdx >= 0 {
                let targetIdx = UInt32(entry.itemIdx)
                if appState.lightboxItemIdx != targetIdx {
                    appState.openLightbox(itemIdx: targetIdx)
                }
            }
            return
        }

        // Wait until the video controller has loaded the matching asset
        guard videoController.player != nil,
              !videoController.playbackFailed,
              videoController.currentItemId == currentItemId || videoController.currentItemId == entry.itemId
        else {
            return
        }

        let key = entryKey(for: entry)
        guard forceSeek || appliedEntryKey != key else { return }
        appliedEntryKey = key
        lastAdvancedEntryKey = ""
        seekGraceUntilUptime = ProcessInfo.processInfo.systemUptime + 0.35

        if videoController.isABLoopEnabled {
            videoController.isABLoopEnabled = false
        }

        let alreadyAtStart = videoController.isPlaying
            && abs(videoController.currentTimeSeconds - entry.startSeconds) <= 0.25
        if forceSeek || !alreadyAtStart {
            videoController.seekAndPlay(toSeconds: entry.startSeconds)
        }
    }

    private func checkAutoAdvance(currentTime: Double) {
        guard highlightReel.isActive,
              let entry = highlightReel.currentEntry,
              entryMatchesCurrentVideo(entry),
              videoController.isPlaying,
              videoController.currentItemId == currentItemId || videoController.currentItemId == entry.itemId
        else { return }

        let key = entryKey(for: entry)
        guard appliedEntryKey == key,
              lastAdvancedEntryKey != key,
              ProcessInfo.processInfo.systemUptime >= seekGraceUntilUptime
        else { return }

        if currentTime >= entry.endSeconds - 0.08 {
            lastAdvancedEntryKey = key
            advanceToNextEntry()
        }
    }

    private func checkEndOfClipFallback() {
        guard highlightReel.isActive,
              let entry = highlightReel.currentEntry,
              entryMatchesCurrentVideo(entry),
              !videoController.playbackFailed,
              videoController.durationSeconds > 0,
              videoController.currentItemId == currentItemId || videoController.currentItemId == entry.itemId
        else { return }

        let key = entryKey(for: entry)
        guard appliedEntryKey == key,
              lastAdvancedEntryKey != key,
              ProcessInfo.processInfo.systemUptime >= seekGraceUntilUptime
        else { return }

        let clipEnd = min(entry.endSeconds, videoController.durationSeconds)
        if videoController.currentTimeSeconds >= clipEnd - 0.20 {
            lastAdvancedEntryKey = key
            advanceToNextEntry()
        }
    }

    private func advanceToNextEntry() {
        appliedEntryKey = ""
        lastAdvancedEntryKey = ""
        if let next = highlightReel.advanceNext() {
            activateEntry(next)
        } else {
            videoController.pause()
            appState.stopHighlightReel()
        }
    }

    private func stepPreviousEntry() {
        appliedEntryKey = ""
        lastAdvancedEntryKey = ""
        if let prev = highlightReel.stepPrevious() {
            activateEntry(prev)
        }
    }

    private func activateEntry(_ target: HighlightReelEntry) {
        if entryMatchesCurrentVideo(target) {
            syncToCurrentEntry(allowCrossItemSwitch: false, forceSeek: true)
        } else if target.itemIdx >= 0 {
            let targetIdx = UInt32(target.itemIdx)
            if appState.lightboxItemIdx != targetIdx {
                appState.openLightbox(itemIdx: targetIdx)
            }
        }
    }
}
