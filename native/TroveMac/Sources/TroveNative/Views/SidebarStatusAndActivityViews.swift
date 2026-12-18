import AppKit
import SwiftUI

// MARK: - Unified Bottom Status Capsule (Merges Activity Queue, Cloud Sync, and Local Capture)

struct SidebarUnifiedStatusPill: View {
    @ObservedObject var appState: AppState
    @ObservedObject var importController: ImportPipelineController
    @ObservedObject var aiModels: AIModelManager
    @ObservedObject var semanticEngine: SemanticSearchEngine
    @ObservedObject var faceEngine: FaceRecognitionEngine
    @ObservedObject var vision: VisionIntelligence
    @ObservedObject var cloudHydration: ICloudHydrationManager
    @ObservedObject var cloudMigrator: ICloudLibraryMigrator
    @ObservedObject var ingest: IngestManager
    @ObservedObject private var cloudSync: CloudSyncStore
    @ObservedObject private var scheduler: TroveBackgroundScheduler = .shared

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ViewState private var showStatusPopover: Bool = false
    @ViewState private var isHovered: Bool = false

    init(
        appState: AppState,
        importController: ImportPipelineController,
        aiModels: AIModelManager,
        semanticEngine: SemanticSearchEngine,
        faceEngine: FaceRecognitionEngine,
        vision: VisionIntelligence,
        cloudHydration: ICloudHydrationManager,
        cloudMigrator: ICloudLibraryMigrator,
        ingest: IngestManager
    ) {
        self.appState = appState
        self.importController = importController
        self.aiModels = aiModels
        self.semanticEngine = semanticEngine
        self.faceEngine = faceEngine
        self.vision = vision
        self.cloudHydration = cloudHydration
        self.cloudMigrator = cloudMigrator
        self.ingest = ingest
        self._cloudSync = ObservedObject(wrappedValue: appState.cloudSync)
    }

    private var mergedQueueTasks: [ActivityTaskItem] {
        appState.mergedActivityTasks(schedulerTasks: scheduler.activeTasks)
    }

    private var activeWatchCount: Int {
        guard ingest.watchEnabled else { return 0 }
        return ingest.watchRules.filter(\.enabled).count
    }

    private var hasCloudStatus: Bool {
        appState.libHandle != nil
            && (appState.isFileProviderCloudLibrary
                || appState.isICloudLibrary
                || appState.isCloudSyncedPath
                || appState.hasSyncConflict
                || !appState.cloudConflictVersions.isEmpty
                || appState.cloudSoftLeasePeer != nil
                || cloudHydration.isHydrating)
    }

    private var hasAttention: Bool {
        appState.hasSyncConflict
            || !appState.cloudConflictVersions.isEmpty
            || appState.needsApplePhotosAuthorization
            || appState.cloudSoftLeasePeer != nil
            || isIngestFailed
    }

    private var isIngestFailed: Bool {
        if case .failed = ingest.serverState { return true }
        return false
    }

    private var dotColor: Color {
        if appState.hasSyncConflict || !appState.cloudConflictVersions.isEmpty { return .red }
        if appState.needsApplePhotosAuthorization || appState.cloudSoftLeasePeer != nil || isIngestFailed { return .orange }
        if !mergedQueueTasks.isEmpty || cloudHydration.isHydrating || appState.cloudSyncState.isBusy { return .accentColor }
        if appState.isCloudSyncedPath && appState.libraryKind == .troveManaged && !appState.syncSafeMode { return .orange }
        if case .running(_, let isFallback) = ingest.serverState { return isFallback ? .orange : .green }
        if (appState.isFileProviderCloudLibrary || appState.isICloudLibrary) && !appState.isCloudSyncPaused { return .green }
        return activeWatchCount > 0 ? .green : Color.secondary.opacity(0.45)
    }

    private var pillSummary: (title: String, trailingBadge: String?, progress: Double?, isBusy: Bool) {
        let tasks = mergedQueueTasks
        // 1. Attention / conflict / error takes top priority.
        if appState.hasSyncConflict || !appState.cloudConflictVersions.isEmpty {
            let cnt = max(1, appState.syncConflictFiles.count + appState.cloudConflictVersions.count)
            return (TroveL10n.f("icloud.ui.s2.strip.conflict", fallback: "云同步冲突 (%lld) · 点按处理", cnt), nil, nil, false)
        }
        if appState.needsApplePhotosAuthorization {
            return (TroveL10n.t("apple_photos.sidebar.auth_required", fallback: "照片权限未开启"), nil, nil, false)
        }
        if let peer = appState.cloudSoftLeasePeer {
            return (TroveL10n.f("icloud.ui.s2.strip.peer_editing", fallback: "%@ 编辑中 · 只读", peer.hostName), nil, nil, false)
        }
        // 2. Active background tasks or cloud hydration.
        if let primary = tasks.first(where: { !$0.isPaused }) ?? tasks.first {
            if primary.isPaused {
                return (primary.title, TroveL10n.t("ai.task.paused", fallback: "已暂停"), nil, false)
            }
            let badge: String? = tasks.count > 1
                ? "\(tasks.count)"
                : (primary.isIndeterminate ? nil : "\(Int((min(1.0, max(0.0, primary.fraction)) * 100).rounded()))%")
            return (primary.title, badge, primary.isIndeterminate ? nil : primary.fraction, true)
        }
        if cloudHydration.isHydrating {
            let frac = cloudHydration.overallFraction
            let pct = frac > 0.005 ? "\(Int((frac * 100).rounded()))%" : nil
            return (TroveL10n.f("icloud.ui.s2.strip.downloading", fallback: "正在下载 %lld 项…", cloudHydration.activeItemIds.count), pct, frac > 0.005 ? frac : nil, true)
        }
        if isIngestFailed {
            return (TroveL10n.t("ingest.strip.failed", fallback: "采集服务异常"), nil, nil, false)
        }
        // 3. Calm idle status summary.
        let sessionBadge = ingest.sessionIngestedCount > 0 ? "+\(ingest.sessionIngestedCount)" : nil
        if appState.isICloudLibrary {
            if appState.isCloudSyncPaused {
                return (TroveL10n.t("icloud.ui.s2.strip.paused", fallback: "iCloud 同步已暂停"), sessionBadge, nil, false)
            }
            if appState.cloudOnlyCount > 0 {
                return (TroveL10n.f("icloud.ui.s2.strip.cloud_only_count", fallback: "iCloud · %@ 项仅云端", TroveFormat.count(appState.cloudOnlyCount)), sessionBadge, nil, false)
            }
            return (TroveL10n.t("icloud.ui.s2.strip.icloud_synced", fallback: "iCloud 已同步"), sessionBadge, nil, false)
        }
        if appState.isFileProviderCloudLibrary {
            if appState.isCloudSyncPaused {
                return (TroveL10n.f("icloud.ui.s2.strip.provider_paused", fallback: "%@ 同步已暂停", appState.cloudProviderName), sessionBadge, nil, false)
            }
            if appState.cloudOnlyCount > 0 {
                return (TroveL10n.f("icloud.ui.s2.strip.provider_cloud_only", fallback: "%@ · %@ 项仅云端", appState.cloudProviderName, TroveFormat.count(appState.cloudOnlyCount)), sessionBadge, nil, false)
            }
            return (
                appState.syncSafeMode
                    ? TroveL10n.f("icloud.ui.s2.strip.provider_safe", fallback: "%@ · 安全模式", appState.cloudProviderName)
                    : TroveL10n.f("icloud.ui.s2.strip.provider_suggest_safe", fallback: "%@ · 建议安全模式", appState.cloudProviderName),
                sessionBadge,
                nil,
                false
            )
        }
        switch ingest.serverState {
        case .running(_, let isFallback):
            if isFallback {
                return (TroveL10n.t("sidebar.status.capture_fallback", fallback: "本地采集（备用端口）"), sessionBadge, nil, false)
            }
            if activeWatchCount > 0 {
                return (TroveL10n.f("sidebar.status.capture_watch", fallback: "采集就绪 · 监控 %d", activeWatchCount), sessionBadge, nil, false)
            }
            return (TroveL10n.t("sidebar.status.capture_ready", fallback: "本地采集就绪"), sessionBadge, nil, false)
        case .stopped:
            if activeWatchCount > 0 {
                return (TroveL10n.f("ingest.strip.watch_only", fallback: "监控 %d 个目录", activeWatchCount), sessionBadge, nil, false)
            }
            return (TroveL10n.t("sidebar.status.quiet_idle", fallback: "服务状态"), sessionBadge, nil, false)
        case .failed:
            return (TroveL10n.t("ingest.strip.failed", fallback: "采集服务异常"), sessionBadge, nil, false)
        }
    }

    var body: some View {
        let state = pillSummary
        let animationsEnabled = appState.displayOptions.enableAnimations
        let shape = RoundedRectangle(
            cornerRadius: state.progress != nil ? TroveGlassTokens.controlRadius : 999,
            style: .continuous
        )

        Button {
            showStatusPopover.toggle()
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    if state.isBusy {
                        ProgressView()
                            .controlSize(.mini)
                            .frame(width: 10, height: 10)
                    } else {
                        Circle()
                            .fill(dotColor)
                            .frame(width: 6, height: 6)
                    }

                    Text(state.title)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(hasAttention || state.isBusy ? .primary : .secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

                    if let badge = state.trailingBadge {
                        Text(badge)
                            .font(.caption2.monospacedDigit().weight(.semibold))
                            .foregroundStyle(Color.accentColor)
                            .fixedSize()
                    }

                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }

                if let prog = state.progress {
                    ProgressView(value: min(1.0, max(0.0, prog)))
                        .progressViewStyle(.linear)
                        .controlSize(.mini)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, state.progress != nil ? 6 : 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                (isHovered || showStatusPopover ? TroveGlassTokens.rowHoverFill : TroveGlassTokens.recessedWellFill),
                in: shape
            )
            .contentShape(shape)
        }
        .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
        .onHover { isHovered = $0 }
        .troveMotion(TroveMotion.hover, value: isHovered, enabled: animationsEnabled)
        .help(TroveL10n.t("sidebar.status.unified_help", fallback: "点按查看后台任务、同步与本地采集详情"))
        .accessibilityLabel(TroveL10n.f("sidebar.status.unified_a11y", fallback: "工作区状态：%@", state.title))
        .popover(isPresented: $showStatusPopover, arrowEdge: .trailing) {
            SidebarUnifiedStatusPopover(
                appState: appState,
                ingest: ingest,
                queueTasks: mergedQueueTasks,
                showCloudSection: hasCloudStatus,
                onDismiss: { showStatusPopover = false }
            )
        }
    }
}

private struct SidebarUnifiedStatusPopover: View {
    @ObservedObject var appState: AppState
    @ObservedObject var ingest: IngestManager
    @ObservedObject private var cloudSync: CloudSyncStore
    @ObservedObject private var scheduler = TroveBackgroundScheduler.shared
    @AppStorage("trove.onboarding.extensionTipDismissed") private var extensionTipDismissed: Bool = false
    let queueTasks: [ActivityTaskItem]
    let showCloudSection: Bool
    let onDismiss: () -> Void

    init(
        appState: AppState,
        ingest: IngestManager,
        queueTasks: [ActivityTaskItem],
        showCloudSection: Bool,
        onDismiss: @escaping () -> Void
    ) {
        self.appState = appState
        self.ingest = ingest
        self._cloudSync = ObservedObject(wrappedValue: appState.cloudSync)
        self.queueTasks = queueTasks
        self.showCloudSection = showCloudSection
        self.onDismiss = onDismiss
    }

    private var activeWatchCount: Int {
        guard ingest.watchEnabled else { return 0 }
        return ingest.watchRules.filter(\.enabled).count
    }

    private var hasConflictAttention: Bool {
        appState.hasSyncConflict || !cloudSync.cloudConflictVersions.isEmpty
    }

    private var hasAnyAttentionAction: Bool {
        hasConflictAttention || appState.needsApplePhotosAuthorization || cloudSync.cloudSoftLeasePeer != nil
    }

    private var throttleBadgeColor: Color {
        switch scheduler.throttleLevel {
        case .normal: return .green
        case .elevated: return .orange
        case .paused, .memoryPressure: return .red
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Section 0: Urgent Attention Actions (Conflict / Apple Photos Auth / Soft Lease Takeover)
            if hasAnyAttentionAction {
                VStack(alignment: .leading, spacing: 8) {
                    if hasConflictAttention {
                        let cnt = max(1, appState.syncConflictFiles.count + cloudSync.cloudConflictVersions.count)
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.caption)
                                .foregroundStyle(.red)
                            Text(TroveL10n.f("icloud.settings.conflict.notice", fallback: "检测到 %d 处同步冲突，已锁定只读保护。", cnt))
                                .font(.caption)
                                .foregroundStyle(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 4)
                            Button(TroveL10n.t("sidebar.status.action.resolve_conflict", fallback: "处理冲突…")) {
                                onDismiss()
                                appState.openBatchSheet(.syncConflict)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(.red)
                            .controlSize(.small)
                        }
                        .padding(8)
                        .background(Color.red.opacity(0.09), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }

                    if appState.needsApplePhotosAuthorization {
                        HStack(spacing: 8) {
                            Image(systemName: "photo.on.rectangle.angled")
                                .font(.caption)
                                .foregroundStyle(.orange)
                            Text(TroveL10n.t("apple_photos.sidebar.auth_required", fallback: "照片权限未开启"))
                                .font(.caption)
                                .foregroundStyle(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 4)
                            Button(TroveL10n.t("sidebar.status.action.authorize_photos", fallback: "前往授权…")) {
                                onDismiss()
                                appState.refreshApplePhotosAuthorization(promptIfNotDetermined: true)
                            }
                            .buttonStyle(.bordered)
                            .tint(.orange)
                            .controlSize(.small)
                        }
                        .padding(8)
                        .background(Color.orange.opacity(0.09), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }

                    if let peer = cloudSync.cloudSoftLeasePeer {
                        HStack(spacing: 8) {
                            Image(systemName: "lock.icloud.fill")
                                .font(.caption)
                                .foregroundStyle(.orange)
                            Text(TroveL10n.f("icloud.settings.lease.peer_editing", fallback: "多机写入保护：「%@」正在编辑，本机已暂切只读。", peer.hostName))
                                .font(.caption)
                                .foregroundStyle(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 4)
                            Button(TroveL10n.t("icloud.action.take_over_lease", fallback: "接管写入")) {
                                onDismiss()
                                appState.takeOverCloudSoftLease()
                            }
                            .buttonStyle(.bordered)
                            .tint(.orange)
                            .controlSize(.small)
                        }
                        .padding(8)
                        .background(Color.orange.opacity(0.09), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                }
                Divider()
            }

            // Section 1: Activity Queue
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Label(TroveL10n.t("sidebar.activity.queue_title", fallback: "活动任务队列"), systemImage: "list.bullet.rectangle.portrait")
                        .font(.subheadline.weight(.semibold))
                    Spacer(minLength: 4)
                    HStack(spacing: 4) {
                        Image(systemName: scheduler.throttleLevel.sfSymbol)
                            .font(.system(size: 9.5, weight: .semibold))
                        Text(scheduler.throttleLevel.label)
                            .font(.caption2.weight(.medium))
                    }
                    .foregroundStyle(throttleBadgeColor)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                    .background(throttleBadgeColor.opacity(0.12), in: Capsule())
                }

                if queueTasks.isEmpty {
                    Text(TroveL10n.t("sidebar.activity.empty", fallback: "当前无活跃后台任务"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ScrollView(.vertical, showsIndicators: queueTasks.count > 3) {
                        VStack(spacing: 6) {
                            ForEach(queueTasks) { item in
                                ActivityTaskRow(item: item, onDismiss: onDismiss)
                            }
                        }
                    }
                    .frame(maxHeight: 160)
                }
            }

            // Section 2: Cloud Sync (shown only when relevant)
            if showCloudSection {
                Divider()
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Label(
                            appState.isICloudLibrary
                                ? TroveL10n.t("sidebar.status.cloud_icloud", fallback: "iCloud 同步")
                                : appState.cloudProviderName,
                            systemImage: "icloud"
                        )
                        .font(.subheadline.weight(.semibold))
                        Spacer()
                        if appState.hasSyncConflict || !appState.cloudConflictVersions.isEmpty {
                            Text(TroveL10n.t("sidebar.status.conflict_tag", fallback: "需要处理冲突"))
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.red)
                        } else if appState.cloudOnlyCount > 0 {
                            Text(
                                appState.isICloudLibrary
                                    ? TroveL10n.f("icloud.ui.s2.strip.cloud_only_count", fallback: "iCloud · %@ 项仅云端", TroveFormat.count(appState.cloudOnlyCount))
                                    : TroveL10n.f("icloud.ui.s2.strip.provider_cloud_only", fallback: "%@ · %@ 项仅云端", appState.cloudProviderName, TroveFormat.count(appState.cloudOnlyCount))
                            )
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        } else {
                            Text(appState.isCloudSyncPaused ? TroveL10n.t("icloud.ui.s2.strip.paused", fallback: "已暂停") : TroveL10n.t("icloud.ui.s2.strip.icloud_synced", fallback: "已同步"))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }

                    HStack(spacing: 8) {
                        if appState.cloudOnlyCount > 0 {
                            Button(TroveL10n.t("sidebar.cloud.download_all", fallback: "下载全部")) {
                                appState.hydrateAllCloudOnly()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                        Spacer()
                        Button(TroveL10n.t("icloud.action.sync_settings", fallback: "同步设置…")) {
                            onDismiss()
                            appState.openSettings(tab: .sync)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            }

            // Section 3: Local Capture & Watch
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Label(TroveL10n.t("ingest.pop.title", fallback: "本地采集与监控"), systemImage: "tray.and.arrow.down")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    switch ingest.serverState {
                    case .running(let port, let isFallback):
                        AIStatusBadge("127.0.0.1:\(String(port))", style: isFallback ? .warning : .active)
                    case .stopped:
                        AIStatusBadge(TroveL10n.t("ingest.badge.stopped", fallback: "已停用"), style: .neutral)
                    case .failed:
                        AIStatusBadge(TroveL10n.t("ingest.badge.err", fallback: "异常"), style: .warning)
                    }
                }

                if case .running(let port, let isFallback) = ingest.serverState, isFallback {
                    Text(TroveL10n.f("ingest.port.fallback", fallback: "首选端口 %@ 被占用，已自动回落至 %@", String(ingest.preferredPort), String(port)))
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Text(
                    ingest.watchEnabled
                        ? TroveL10n.f("ingest.pop.watch_on", fallback: "目录监控已开启（%d / %d 条生效）", activeWatchCount, ingest.watchRules.count)
                        : TroveL10n.t("ingest.pop.watch_off", fallback: "目录监控未开启")
                )
                .font(.caption)
                .foregroundStyle(.secondary)

                let recent = Array(ingest.recentIngests.prefix(4))
                if !recent.isEmpty {
                    VStack(spacing: 4) {
                        ForEach(recent) { rec in
                            let inCurrentLib = ingest.isRecentIngest(rec, matchingLibraryPath: appState.libraryPath)
                            Button {
                                if ingest.revealRecentIngest(rec, in: appState) {
                                    onDismiss()
                                }
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: rec.source.lowercased() == "watch" ? "folder.badge.plus" : "globe")
                                        .font(.caption)
                                        .foregroundStyle(inCurrentLib ? Color.accentColor : Color.secondary)
                                        .frame(width: 14)
                                    Text(rec.name)
                                        .font(.caption)
                                        .foregroundStyle(inCurrentLib ? .primary : .secondary)
                                        .lineLimit(1)
                                    Spacer(minLength: 4)
                                }
                                .padding(.horizontal, 6)
                                .padding(.vertical, 4)
                                .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(rec.itemId == nil)
                        }
                    }
                } else if !extensionTipDismissed,
                          appState.libHandle != nil,
                          !DemoLibraryGenerator.isDemoLibraryPath(appState.libraryPath),
                          ingest.sessionIngestedCount == 0
                {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            Image(systemName: "puzzlepiece.extension")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(Color.accentColor)
                            Text(TroveL10n.t("onboarding.ext_tip.body", fallback: "想一键收集网页图片与视频帧？"))
                                .font(.caption)
                                .foregroundStyle(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 4)
                            TroveGlassIconButton(systemImage: "xmark.circle.fill", size: 24, iconSize: 13, isCircular: true) {
                                extensionTipDismissed = true
                            }
                            .help(TroveL10n.t("onboarding.ext_tip.dismiss_help", fallback: "不再显示此提示"))
                            .accessibilityLabel(TroveL10n.t("onboarding.ext_tip.dismiss_a11y", fallback: "关闭扩展提示"))
                        }
                        Button(TroveL10n.t("onboarding.ext_tip.cta", fallback: "安装浏览器扩展")) {
                            extensionTipDismissed = true
                            onDismiss()
                            appState.openSettings(tab: .ingest)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                    .padding(8)
                    .troveRecessedWell(cornerRadius: TroveGlassTokens.controlRadius)
                }

                HStack(spacing: 8) {
                    Button(TroveL10n.t("ingest.test_conn", fallback: "测试连接")) {
                        Task { _ = await ingest.testConnection() }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(!ingest.serverState.isRunning || ingest.isTestingConnection)

                    if let health = ingest.lastHealthResult {
                        Text(health.ok ? String(format: "%.0f ms", health.latencyMs) : TroveL10n.t("ingest.pop.test_fail", fallback: "失败"))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(health.ok ? .green : .orange)
                    }

                    Spacer()

                    Button(TroveL10n.t("ingest.pop.settings", fallback: "采集设置…")) {
                        onDismiss()
                        appState.openSettings(tab: .ingest)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
        }
        .padding(14)
        .frame(width: 332)
        .background(Color(nsColor: .windowBackgroundColor).opacity(0.84))
    }
}

/// Shared Liquid Glass Activity Queue Popover used by `CollapsedSidebarActivityPill`
/// so every long-running background task remains visible, inspectable, jumpable,
/// and cancellable even when the sidebar is collapsed.
struct ActivityQueuePopoverContent: View {
    let appState: AppState
    @ObservedObject private var scheduler = TroveBackgroundScheduler.shared
    let queueTasks: [ActivityTaskItem]
    let onDismiss: () -> Void

    private var throttleBadgeColor: Color {
        switch scheduler.throttleLevel {
        case .normal: return .green
        case .elevated: return .orange
        case .paused, .memoryPressure: return .red
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Label(TroveL10n.t("sidebar.activity.queue_title", fallback: "活动任务队列"), systemImage: "list.bullet.rectangle.portrait")
                    .font(.subheadline.weight(.semibold))
                    .symbolRenderingMode(.hierarchical)
                Spacer(minLength: 4)
                HStack(spacing: 4) {
                    Image(systemName: scheduler.throttleLevel.sfSymbol)
                        .font(.system(size: 9.5, weight: .semibold))
                    Text(scheduler.throttleLevel.label)
                        .font(.caption2.weight(.medium))
                }
                .foregroundStyle(throttleBadgeColor)
                .padding(.horizontal, 8)
                .padding(.vertical, 2)
                .background(throttleBadgeColor.opacity(0.12), in: Capsule())
                .help(
                    scheduler.isLowPowerMode
                        ? TroveL10n.f("sidebar.activity.thermal_low_power", fallback: "系统热状态：%@ · 低电量模式", scheduler.thermalStateDisplayLabel)
                        : TroveL10n.f("sidebar.activity.thermal_help", fallback: "系统热状态：%@", scheduler.thermalStateDisplayLabel)
                )
            }

            HStack {
                let paused = queueTasks.filter(\.isPaused).count
                Text(paused == 0
                    ? TroveL10n.f("sidebar.activity.in_progress", fallback: "%d 项进行中", queueTasks.count)
                    : TroveL10n.f("activity.running_paused", fallback: "%d 项进行中 · %d 项已暂停", queueTasks.count - paused, paused))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer()
                Button(WorkText.t("tasks")) {
                    onDismiss()
                    DispatchQueue.main.async { appState.workbench.panel = .tasks }
                }
                .buttonStyle(.borderless)
                if scheduler.hasActiveAITasks {
                    TroveGlassPillButton(title: TroveL10n.t("sidebar.activity.cancel_all_ai", fallback: "取消全部 AI 任务"), style: .subtle, compact: true) {
                        scheduler.cancelAllAITasks()
                    }
                }
            }

            TroveGlassDivider()

            if queueTasks.isEmpty {
                Text(TroveL10n.t("sidebar.activity.empty", fallback: "当前无活跃后台任务"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 48)
            } else {
                ScrollView(.vertical, showsIndicators: queueTasks.count > 4) {
                    VStack(spacing: 8) {
                        ForEach(queueTasks) { item in
                            ActivityTaskRow(item: item, onDismiss: onDismiss)
                        }
                    }
                }
                .frame(maxHeight: 300)
            }

            TroveGlassDivider()

            HStack(spacing: 8) {
                TroveGlassPillButton(title: TroveL10n.t("sidebar.activity.open_intel", fallback: "打开智能中心…"), systemImage: "sparkles", style: .subtle, compact: true) {
                    onDismiss()
                    appState.openAIStudio(tab: .overview)
                }
                Spacer()
                TroveGlassPillButton(title: TroveL10n.t("common.close", fallback: "关闭"), style: .subtle, compact: true) {
                    onDismiss()
                }
            }
        }
        .padding(14)
        .frame(width: 332)
        .troveGlassPanel(edge: .floating)
    }
}

/// Isolated floating Activity Queue pill shown in the bottom-leading corner of the canvas ONLY
/// when the sidebar is collapsed (`columnVisibility == .detailOnly`) and at least one background
/// task is active — keeps background progress reachable without modifying toolbar items (zero jitter).
struct CollapsedSidebarActivityPill: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var importController: ImportPipelineController
    @ObservedObject private var aiModels: AIModelManager
    @ObservedObject private var semanticEngine: SemanticSearchEngine
    @ObservedObject private var faceEngine: FaceRecognitionEngine
    @ObservedObject private var vision: VisionIntelligence
    @ObservedObject private var cloudHydration: ICloudHydrationManager
    @ObservedObject private var cloudMigrator: ICloudLibraryMigrator
    @ObservedObject private var cloudSync: CloudSyncStore
    @ObservedObject private var scheduler = TroveBackgroundScheduler.shared
    let isSidebarCollapsed: Bool

    @ViewState private var showPopover: Bool = false
    @ViewState private var isHovered: Bool = false

    init(appState: AppState, isSidebarCollapsed: Bool) {
        self.appState = appState
        self._importController = ObservedObject(wrappedValue: appState.importController)
        self._aiModels = ObservedObject(wrappedValue: appState.aiModels)
        self._semanticEngine = ObservedObject(wrappedValue: appState.semanticEngine)
        self._faceEngine = ObservedObject(wrappedValue: appState.faceEngine)
        self._vision = ObservedObject(wrappedValue: appState.vision)
        self._cloudHydration = ObservedObject(wrappedValue: appState.cloudHydration)
        self._cloudMigrator = ObservedObject(wrappedValue: appState.cloudMigrator)
        self._cloudSync = ObservedObject(wrappedValue: appState.cloudSync)
        self.isSidebarCollapsed = isSidebarCollapsed
    }

    var body: some View {
        let queueTasks = isSidebarCollapsed
            ? appState.mergedActivityTasks(schedulerTasks: scheduler.activeTasks)
            : []

        if isSidebarCollapsed, let primary = queueTasks.first(where: { !$0.isPaused }) ?? queueTasks.first {
            Button {
                showPopover.toggle()
            } label: {
                HStack(spacing: 8) {
                    if primary.isPaused {
                        Image(systemName: "pause.circle")
                            .accessibilityLabel(TroveL10n.t("ai.task.paused", fallback: "已暂停"))
                    } else {
                        ProgressView().controlSize(.mini)
                    }
                    Image(systemName: primary.kind.sfSymbol)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                    Text(primary.title)
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: 150, alignment: .leading)
                    if queueTasks.count > 1 {
                        Text("\(queueTasks.count)")
                            .font(.caption2.weight(.semibold).monospacedDigit())
                            .foregroundStyle(Color.accentColor)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.accentColor.opacity(0.16), in: Capsule())
                    } else if !primary.isIndeterminate {
                        Text("\(Int((primary.fraction * 100).rounded()))%")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .troveGlassCapsule(interactive: true)
                .opacity(isHovered ? 1.0 : 0.94)
            }
            .buttonStyle(.plain)
            .onHover { isHovered = $0 }
            .help(TroveL10n.t("sidebar.activity.open_queue_help", fallback: "点按打开多任务活动队列，查看进度、切回任务窗口或取消单个后台任务"))
            .accessibilityLabel(TroveL10n.f("sidebar.activity.a11y", fallback: "后台活动任务：%@，共 %d 项", primary.title, max(1, queueTasks.count)))
            .popover(isPresented: $showPopover, arrowEdge: .top) {
                ActivityQueuePopoverContent(
                    appState: appState,
                    queueTasks: queueTasks,
                    onDismiss: { showPopover = false }
                )
            }
            .padding(.leading, 14)
            .padding(.bottom, 14)
        }
    }
}
