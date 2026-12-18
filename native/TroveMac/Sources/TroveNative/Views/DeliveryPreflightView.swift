import SwiftUI

struct DeliveryPreflightView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var controller: BackgroundExportController
    @ViewState private var removed: Set<String> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let plan = controller.pendingDelivery {
                let blocked = plan.issues.filter { !$0.ready }
                Text(TroveL10n.t("delivery.check", fallback: "导出预检")).font(.title2.bold())
                Text(TroveL10n.f("delivery.summary", fallback: "本次请求 %d 项，可导出 %d 项，需处理 %d 项", plan.requestCount, plan.readyCount, blocked.count))
                    .font(.headline.monospacedDigit())
                Text(blocked.isEmpty ? TroveL10n.t("delivery.warnings", fallback: "有同名或隐私提示，请核对后确认。") : TroveL10n.t("delivery.blocked", fallback: "在处理下列问题前，尚未写入任何文件。")).foregroundStyle(.secondary)
                Text(plan.request.destination.path)
                    .font(.caption.monospaced()).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                List(plan.issues) { issue in
                    HStack(spacing: 10) {
                        Image(systemName: issue.ready ? "info.circle" : "exclamationmark.triangle")
                            .foregroundStyle(issue.ready ? Color.accentColor : Color.orange)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(issue.title).lineLimit(1).truncationMode(.middle)
                            Text(issue.detail).font(.callout).foregroundStyle(.secondary)
                        }
                        .opacity(removed.contains(issue.id) ? 0.55 : 1)
                        Spacer()
                        if !issue.ready && plan.readyCount > 0 {
                            Button(removed.contains(issue.id) ? TroveL10n.t("delivery.restore", fallback: "恢复") : TroveL10n.t("delivery.removed", fallback: "从本次导出移除")) {
                                if !removed.insert(issue.id).inserted { removed.remove(issue.id) }
                            }.buttonStyle(.bordered)
                        }
                    }.padding(.vertical, 5)
                }
                if !blocked.isEmpty { Text(TroveL10n.t("delivery.sequence", fallback: "保留原始序号。移除的项目会标为跳过，不会重试。")).font(.caption).foregroundStyle(.secondary) }
                if !plan.cloudIDs.isEmpty && appState.supportsCloudHydration {
                    Button(TroveL10n.t("delivery.download", fallback: "下载并重新检查")) { controller.reviewDelivery(plan, appState: appState, proceed: false, download: true) }
                }
                HStack {
                    Button(TroveL10n.t("delivery.back", fallback: "返回调整")) { controller.pendingDelivery = nil }.keyboardShortcut(.cancelAction)
                    Button(TroveL10n.t("delivery.recheck", fallback: "重新检查")) { controller.reviewDelivery(plan, appState: appState, proceed: false) }
                    Spacer()
                    if controller.checkingDelivery {
                        ProgressView().controlSize(.small)
                    } else if plan.readyCount > 0 {
                        Button(blocked.isEmpty ? TroveL10n.f("delivery.confirm", fallback: "确认导出 %d 项", plan.readyCount) : TroveL10n.f("delivery.partial", fallback: "仅导出可用的 %d 项", plan.readyCount)) {
                            var approved = plan
                            approved.removed = removed
                            controller.reviewDelivery(approved, appState: appState, proceed: true)
                        }.buttonStyle(.borderedProminent)
                    }
                }
            }
        }
        .disabled(controller.checkingDelivery)
        .padding(20).frame(width: 620, height: 470)
        .interactiveDismissDisabled(controller.checkingDelivery)
    }
}
