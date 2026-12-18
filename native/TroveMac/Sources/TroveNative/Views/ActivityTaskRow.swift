import SwiftUI

/// Both sidebar presentations expose the same actions and progress.
struct ActivityTaskRow: View {
    let item: ActivityTaskItem
    let onDismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: item.kind.sfSymbol)
                    .font(.system(size: 11, weight: .medium))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 14, height: 14)

                Text(item.title)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

                if item.isPaused {
                    Text(TroveL10n.t("ai.task.paused", fallback: "已暂停"))
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                }

                if let openUI = item.onOpenUI {
                    TroveGlassIconButton(
                        systemImage: "arrow.up.forward.square",
                        size: 24,
                        iconSize: 11.5
                    ) {
                        onDismiss()
                        openUI()
                    }
                    .help(TroveL10n.t("sidebar.activity.open_ui_help", fallback: "查看任务详情"))
                    .accessibilityLabel(TroveL10n.f("sidebar.activity.open_ui_a11y", fallback: "查看任务 %@ 的详情", item.title))
                }

                if item.canPause, let togglePause = item.onTogglePause {
                    TroveGlassIconButton(
                        systemImage: item.isPaused ? "play.circle.fill" : "pause.circle.fill",
                        size: 24,
                        iconSize: 12,
                        isActive: item.isPaused
                    ) {
                        togglePause()
                    }
                    .help(
                        item.isPaused
                            ? TroveL10n.t("sidebar.activity.resume_help", fallback: "继续此任务")
                            : TroveL10n.t("sidebar.activity.pause_help", fallback: "暂停此任务")
                    )
                    .accessibilityLabel(
                        item.isPaused
                            ? TroveL10n.f("sidebar.activity.resume_a11y", fallback: "继续任务 %@", item.title)
                            : TroveL10n.f("sidebar.activity.pause_a11y", fallback: "暂停任务 %@", item.title)
                    )
                }

                if item.canCancel, let cancel = item.onCancel {
                    TroveGlassIconButton(
                        systemImage: "xmark.circle.fill",
                        size: 24,
                        iconSize: 12
                    ) {
                        cancel()
                    }
                    .help(TroveL10n.t("sidebar.activity.cancel_help", fallback: "取消此任务"))
                    .accessibilityLabel(TroveL10n.f("sidebar.activity.cancel_a11y", fallback: "取消任务 %@", item.title))
                }
            }
            if !item.detail.isEmpty {
                Text(item.detail)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .help(item.detail)
            }
            if item.isIndeterminate && !item.isPaused {
                ProgressView()
                    .progressViewStyle(.linear)
                    .controlSize(.small)
            } else {
                ProgressView(value: min(1.0, max(0.0, item.fraction)))
                    .progressViewStyle(.linear)
                    .controlSize(.small)
                    .tint(item.isPaused ? Color.secondary : Color.accentColor)
            }
        }
        .padding(8)
        .troveRecessedWell(cornerRadius: TroveGlassTokens.controlRadius)
    }
}
