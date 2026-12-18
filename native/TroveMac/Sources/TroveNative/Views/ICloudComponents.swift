import AppKit
import Foundation
import SwiftUI

// MARK: - Cloud Sync Status Palette Helpers

extension CloudSyncState {
    var tintColor: Color {
        switch self {
        case .local:
            return .secondary
        case .hydratingIndex, .transferring, .remoteReloading:
            return .accentColor
        case .idleSynced:
            return .green
        case .leaseContended:
            return .orange
        case .conflicted:
            return .red
        case .offlineOrPaused:
            return .secondary
        }
    }

    var compactBadgeLabel: String {
        switch self {
        case .local:
            return TroveL10n.t("icloud.status.local", fallback: "本地")
        case .hydratingIndex:
            return TroveL10n.t("icloud.ui.s2.badge.hydrating", fallback: "获取索引")
        case .idleSynced:
            return "iCloud"
        case .transferring(let dl, let ul):
            let total = dl + ul
            return total > 0
                ? TroveL10n.f("icloud.ui.s2.badge.syncing_count", fallback: "同步 %lld", total)
                : TroveL10n.t("icloud.ui.s2.badge.syncing", fallback: "同步中")
        case .remoteReloading:
            return TroveL10n.t("icloud.ui.s2.badge.reloading", fallback: "更新中")
        case .leaseContended:
            return TroveL10n.t("icloud.ui.s2.badge.other_mac", fallback: "他机编辑")
        case .conflicted(let cnt):
            return TroveL10n.f("icloud.ui.s2.badge.conflict_count", fallback: "冲突 %lld", max(1, cnt))
        case .offlineOrPaused:
            return TroveL10n.t("icloud.status.paused", fallback: "已暂停")
        }
    }
}

extension CloudItemResidency {
    var tintColor: Color {
        switch self {
        case .localOnly:
            return .secondary
        case .downloadedSynced:
            return .green
        case .cloudOnly:
            return .accentColor
        case .downloading, .uploading:
            return .accentColor
        case .conflicted:
            return .red
        case .error:
            return .orange
        }
    }
}

// MARK: - Compact Sidebar Header Cloud Status Pill + Popover

struct ICloudStatusCompactPill: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var cloudSync: CloudSyncStore
    @ViewState private var showPopover: Bool = false

    init(appState: AppState) {
        self.appState = appState
        self._cloudSync = ObservedObject(wrappedValue: appState.cloudSync)
    }

    private var shouldShow: Bool {
        appState.libHandle != nil
            && (appState.isFileProviderCloudLibrary
                || appState.isICloudLibrary
                || appState.isCloudSyncedPath
                || appState.hasSyncConflict
                || !appState.cloudConflictVersions.isEmpty
                || appState.cloudSoftLeasePeer != nil
                || appState.isHydratingLibraryIndex)
    }

    private var state: CloudSyncState {
        if appState.hasSyncConflict || !appState.cloudConflictVersions.isEmpty {
            return .conflicted(max(1, appState.syncConflictFiles.count + appState.cloudConflictVersions.count))
        }
        if appState.isHydratingLibraryIndex {
            return .hydratingIndex(0.0)
        }
        if let peer = appState.cloudSoftLeasePeer {
            return .leaseContended(peer)
        }
        if appState.supportsCloudHydration {
            return appState.cloudSyncState
        }
        if appState.isCloudSyncedPath {
            return appState.syncSafeMode
                ? .idleSynced
                : .offlineOrPaused(TroveL10n.t("icloud.ui.s2.suggest_sync_safe", fallback: "建议开启安全模式"))
        }
        return .local
    }

    var body: some View {
        if shouldShow {
            let st = state
            let tint = st.tintColor
            Button {
                showPopover.toggle()
            } label: {
                HStack(spacing: 3) {
                    if st.isBusy {
                        ProgressView()
                            .controlSize(.mini)
                            .scaleEffect(0.7)
                            .frame(width: 10, height: 10)
                    } else {
                        Image(systemName: st.sfSymbol)
                            .font(.system(size: 9.5, weight: .semibold))
                    }
                    if appState.cloudOnlyCount > 0 && st == .idleSynced {
                        Text("\(appState.cloudOnlyCount)")
                            .font(.system(size: 9.5, weight: .semibold).monospacedDigit())
                    } else if st != .idleSynced {
                        Text(st.compactBadgeLabel)
                            .font(.system(size: 9.5, weight: .semibold))
                            .lineLimit(1)
                    }
                }
                .foregroundStyle(tint)
                .padding(.horizontal, 5.5)
                .padding(.vertical, 1.5)
                .background(tint.opacity(0.13), in: Capsule())
                .overlay(
                    Capsule()
                        .strokeBorder(tint.opacity(0.30), lineWidth: 0.5)
                )
            }
            .buttonStyle(.plain)
            .fixedSize()
            .help(st.label)
            .accessibilityLabel(
                appState.isICloudLibrary
                    ? TroveL10n.f("icloud.ui.s2.a11y.icloud_status", fallback: "iCloud 同步状态：%@", st.label)
                    : TroveL10n.f("icloud.ui.s2.a11y.provider_status", fallback: "%@ 同步状态：%@", appState.cloudProviderName, st.label)
            )
            .popover(isPresented: $showPopover, arrowEdge: .trailing) {
                ICloudStatusPopover(appState: appState) {
                    showPopover = false
                }
            }
        }
    }
}

// MARK: - Sidebar Footer Compact iCloud Status Strip

struct ICloudSidebarStatusStrip: View {
    @ObservedObject var appState: AppState
    @ObservedObject var hydration: ICloudHydrationManager
    @ObservedObject private var cloudSync: CloudSyncStore
    @ViewState private var showPopover: Bool = false
    @ViewState private var isHovered: Bool = false

    init(appState: AppState, hydration: ICloudHydrationManager) {
        self.appState = appState
        self.hydration = hydration
        self._cloudSync = ObservedObject(wrappedValue: appState.cloudSync)
    }

    private var shouldShow: Bool {
        appState.libHandle != nil
            && (appState.isFileProviderCloudLibrary
                || appState.isICloudLibrary
                || appState.isCloudSyncedPath
                || appState.hasSyncConflict
                || !appState.cloudConflictVersions.isEmpty
                || appState.cloudSoftLeasePeer != nil
                || hydration.isHydrating)
    }

    private var dotColor: Color {
        if appState.hasSyncConflict || !appState.cloudConflictVersions.isEmpty { return .red }
        if appState.needsApplePhotosAuthorization { return .orange }
        if appState.cloudSoftLeasePeer != nil { return .orange }
        if appState.isCloudSyncPaused { return .secondary.opacity(0.55) }
        if hydration.isHydrating || appState.cloudSyncState.isBusy { return .accentColor }
        if appState.isCloudSyncedPath && appState.libraryKind == .troveManaged && !appState.syncSafeMode {
            return .orange
        }
        return .green
    }

    private var summaryLine: String {
        if appState.hasSyncConflict || !appState.cloudConflictVersions.isEmpty {
            let cnt = max(1, appState.syncConflictFiles.count + appState.cloudConflictVersions.count)
            return TroveL10n.f("icloud.ui.s2.strip.conflict", fallback: "云同步冲突 (%lld) · 点按处理", cnt)
        }
        if appState.needsApplePhotosAuthorization {
            return TroveL10n.t("apple_photos.sidebar.auth_required", fallback: "照片权限未开启")
        }
        if let peer = appState.cloudSoftLeasePeer {
            return TroveL10n.f("icloud.ui.s2.strip.peer_editing", fallback: "%@ 编辑中 · 只读", peer.hostName)
        }
        if hydration.isHydrating {
            let frac = hydration.overallFraction
            if frac > 0.005 {
                let pct = Int((frac * 100).rounded())
                return TroveL10n.f("icloud.ui.s2.strip.downloading_pct", fallback: "正在下载 %lld 项 (%lld%%)", hydration.activeItemIds.count, pct)
            }
            return TroveL10n.f("icloud.ui.s2.strip.downloading", fallback: "正在下载 %lld 项…", hydration.activeItemIds.count)
        }
        if appState.isCloudSyncPaused {
            return appState.isICloudLibrary
                ? TroveL10n.t("icloud.ui.s2.strip.paused", fallback: "iCloud 同步已暂停")
                : TroveL10n.f("icloud.ui.s2.strip.provider_paused", fallback: "%@ 同步已暂停", appState.cloudProviderName)
        }
        if appState.isICloudLibrary {
            if appState.cloudOnlyCount > 0 {
                return TroveL10n.f("icloud.ui.s2.strip.cloud_only_count", fallback: "iCloud · %@ 项仅云端", TroveFormat.count(appState.cloudOnlyCount))
            }
            return appState.syncSafeMode
                ? TroveL10n.t("icloud.ui.s2.strip.icloud_synced_safe", fallback: "iCloud 已同步 · 安全模式")
                : TroveL10n.t("icloud.ui.s2.strip.icloud_synced", fallback: "iCloud 已同步")
        }
        if appState.supportsCloudHydration && appState.cloudOnlyCount > 0 {
            return TroveL10n.f("icloud.ui.s2.strip.provider_cloud_only", fallback: "%@ · %@ 项仅云端", appState.cloudProviderName, TroveFormat.count(appState.cloudOnlyCount))
        }
        return appState.syncSafeMode
            ? TroveL10n.f("icloud.ui.s2.strip.provider_safe", fallback: "%@ · 安全模式", appState.cloudProviderName)
            : TroveL10n.f("icloud.ui.s2.strip.provider_suggest_safe", fallback: "%@ · 建议安全模式", appState.cloudProviderName)
    }

    var body: some View {
        if shouldShow {
            Button {
                showPopover.toggle()
            } label: {
                HStack(spacing: 6) {
                    Circle()
                        .fill(dotColor)
                        .frame(width: 6, height: 6)

                    Text(summaryLine)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)

                    Spacer(minLength: 4)

                    if appState.cloudStorageSummary.cloudOnlyBytes > 0 {
                        Text(TroveFormat.formatStorageBytes(appState.cloudStorageSummary.cloudOnlyBytes))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.tertiary)
                    }

                    Image(systemName: "chevron.right")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 12)
                .frame(height: 26)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(isHovered ? Color.primary.opacity(0.06) : Color.clear)
                        .padding(.horizontal, 6)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { isHovered = $0 }
            .help(
                appState.isICloudLibrary
                    ? TroveL10n.t("icloud.ui.s2.strip.help_icloud", fallback: "查看 iCloud 同步健康状态与储存空间分布")
                    : TroveL10n.f("icloud.ui.s2.strip.help_provider", fallback: "查看 %@ 云盘同步安全状态", appState.cloudProviderName)
            )
            .popover(isPresented: $showPopover, arrowEdge: .trailing) {
                ICloudStatusPopover(appState: appState) {
                    showPopover = false
                }
            }
        }
    }
}

// MARK: - Rich Liquid Glass Sync Health Popover

struct ICloudStatusPopover: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var cloudSync: CloudSyncStore
    @ObservedObject private var hydration: ICloudHydrationManager
    let onDismiss: () -> Void

    init(appState: AppState, onDismiss: @escaping () -> Void) {
        self.appState = appState
        self._cloudSync = ObservedObject(wrappedValue: appState.cloudSync)
        self._hydration = ObservedObject(wrappedValue: appState.cloudHydration)
        self.onDismiss = onDismiss
    }

    var body: some View {
        let sum = appState.cloudStorageSummary
        let hasConflict = appState.hasSyncConflict || !appState.cloudConflictVersions.isEmpty
        // Only non-File-Provider sync folders (e.g. Syncthing / Resilio) use the advisory-only view;
        // every macOS File Provider (iCloud Drive + ~/Library/CloudStorage/*) gets full parity.
        let isUnmanagedSyncFolder = appState.isCloudSyncedPath && !appState.supportsCloudHydration
        let headerIcon: String = {
            if appState.needsApplePhotosAuthorization {
                return "photo.on.rectangle.angled"
            }
            if isUnmanagedSyncFolder {
                if hasConflict { return "exclamationmark.icloud.fill" }
                if appState.libraryKind == .troveManaged && !appState.syncSafeMode { return "exclamationmark.shield.fill" }
                return "checkmark.shield.fill"
            }
            return appState.cloudSyncState.sfSymbol
        }()
        let headerTint: Color = {
            if appState.needsApplePhotosAuthorization {
                return .orange
            }
            if isUnmanagedSyncFolder {
                if hasConflict { return .red }
                if appState.libraryKind == .troveManaged && !appState.syncSafeMode { return .orange }
                return .green
            }
            return appState.cloudSyncState.tintColor
        }()
        let headerTitle: String = {
            if appState.isApplePhotosLibrary {
                return TroveL10n.t("apple_photos.popover.title", fallback: "Apple 照片 / iCloud 照片")
            }
            return appState.isICloudLibrary
                ? TroveL10n.t("icloud.ui.s2.popover.title_icloud", fallback: "iCloud Drive 同步")
                : TroveL10n.f("icloud.ui.s2.popover.title_provider", fallback: "%@ 云盘状态", appState.cloudProviderName)
        }()
        let headerSubtitle: String = {
            if isUnmanagedSyncFolder {
                if hasConflict {
                    return TroveL10n.f("icloud.ui.s2.popover.sub_conflict", fallback: "检测到 %lld 处云同步冲突（已只读保护）", max(1, appState.syncConflictFiles.count))
                }
                if appState.libraryKind == .troveManaged {
                    return appState.syncSafeMode
                        ? TroveL10n.t("icloud.ui.s2.popover.sub_sync_safe", fallback: "已开启 Sync-Safe 安全模式（单文件 DELETE 日志）")
                        : TroveL10n.t("icloud.ui.s2.popover.sub_wal_warn", fallback: "当前为 WAL 模式 · 建议开启云同步安全模式")
                }
                if appState.libraryKind == .inPlaceFolder {
                    return TroveL10n.t("icloud.ui.s2.popover.sub_inplace", fallback: "原位文件夹模式 · 索引存于本机，零目录污染")
                }
                return TroveL10n.t("icloud.ui.s2.popover.sub_third_party", fallback: "第三方云盘路径 · 建议迁移为 .trovelib 并开启安全模式")
            }
            return appState.cloudSyncState.label
        }()

        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 8) {
                Image(systemName: headerIcon)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(headerTint)
                VStack(alignment: .leading, spacing: 1) {
                    Text(headerTitle)
                        .font(.subheadline.weight(.semibold))
                    Text(headerSubtitle)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                if appState.syncSafeMode {
                    AIStatusBadge(TroveL10n.t("icloud.ui.s2.badge.sync_safe", fallback: "安全模式"), style: .active)
                } else if appState.isCloudSyncedPath && appState.libraryKind == .troveManaged {
                    AIStatusBadge("WAL", style: .warning)
                }
            }

            if appState.needsApplePhotosAuthorization {
                let isUndetermined = (appState.applePhotosAuthState == .notDetermined)
                VStack(alignment: .leading, spacing: 6) {
                    Label {
                        Text(TroveL10n.t("apple_photos.popover.auth_title", fallback: "尚未获得系统「照片」访问权限"))
                            .font(.caption.weight(.medium))
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                    }
                    Text(TroveL10n.t(
                        "apple_photos.popover.auth_desc",
                        fallback: "缩略图空白并非网络故障，而是当前应用签名缺少「照片」权限。请在「系统设置 → 隐私与安全性 → 照片」中重新开启 Trove，返回后将自动恢复。"
                    ))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 6) {
                        Button(
                            isUndetermined
                                ? TroveL10n.t("apple_photos.banner.grant_btn", fallback: "授权访问")
                                : TroveL10n.t("apple_photos.banner.open_settings_btn", fallback: "打开系统设置…")
                        ) {
                            onDismiss()
                            Task { @MainActor in
                                await appState.requestApplePhotosReauthorization()
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.orange)
                        .controlSize(.mini)

                        Button(TroveL10n.t("action.recheck", fallback: "重新检测")) {
                            appState.refreshApplePhotosAuthorization(promptIfNotDetermined: false)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            } else if hasConflict {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                    Text(TroveL10n.f("icloud.ui.s2.popover.conflict_banner", fallback: "检测到 %lld 处冲突，已只读保护", max(1, appState.syncConflictFiles.count + appState.cloudConflictVersions.count)))
                        .font(.caption)
                        .foregroundStyle(.primary)
                    Spacer()
                    Button(TroveL10n.t("icloud.ui.s2.btn.resolve", fallback: "解决…")) {
                        onDismiss()
                        appState.openBatchSheet(.syncConflict)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .controlSize(.mini)
                }
                .padding(8)
                .background(Color.red.opacity(0.10), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            } else if let peer = appState.cloudSoftLeasePeer {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Image(systemName: "lock.icloud.fill")
                            .foregroundStyle(.orange)
                        Text(TroveL10n.f("icloud.ui.s2.popover.peer_editing", fallback: "「%@」正在编辑此资源库", peer.hostName))
                            .font(.caption.weight(.medium))
                    }
                    HStack(spacing: 6) {
                        Button(TroveL10n.t("icloud.ui.s2.btn.refresh_latest", fallback: "刷新最新")) {
                            appState.refreshCloudStatus(silent: false)
                            appState.reloadLibrary()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)

                        Button(TroveL10n.t("icloud.action.take_over_lease", fallback: "接管写入")) {
                            appState.takeOverCloudSoftLease()
                            onDismiss()
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.orange)
                        .controlSize(.mini)
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            if isUnmanagedSyncFolder {
                thirdPartyCloudSection(hasConflict: hasConflict)
            } else {
                if hydration.isHydrating {
                    VStack(alignment: .leading, spacing: 5) {
                        HStack {
                            Text(TroveL10n.f("icloud.ui.s2.popover.downloading_file", fallback: "正在下载：%@", hydration.currentFileName))
                                .font(.caption2.weight(.medium))
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            Button(TroveL10n.t("icloud.ui.s2.btn.cancel", fallback: "取消")) {
                                hydration.cancelAll(provider: appState.cloudProvider)
                            }
                            .buttonStyle(.borderless)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        }
                        if hydration.overallFraction > 0.005 {
                            ProgressView(value: hydration.overallFraction)
                                .progressViewStyle(.linear)
                                .controlSize(.small)
                        } else {
                            ProgressView()
                                .progressViewStyle(.linear)
                                .controlSize(.small)
                        }
                    }
                    .padding(8)
                    .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }

                Divider()

                ICloudStorageUsageBar(summary: sum)
            }

            if let host = appState.lastWriterHostName, !host.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "laptopcomputer")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                    Text(TroveL10n.f("icloud.ui.s2.popover.last_writer", fallback: "最近写入：%@", host))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    if let ts = appState.lastWriterTimestampMs, ts > 0 {
                        Spacer()
                        Text(TroveFormat.dateMs(ts))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.tertiary)
                    }
                }
            }

            Divider()

            HStack(spacing: 6) {
                Button {
                    if appState.isApplePhotosLibrary {
                        if appState.needsApplePhotosAuthorization {
                            appState.refreshApplePhotosAuthorization(promptIfNotDetermined: true)
                        } else {
                            Task { @MainActor in
                                await appState.syncApplePhotosNow(silent: false, forceFull: true)
                            }
                        }
                    } else {
                        appState.refreshCloudStatus(silent: false)
                        if isUnmanagedSyncFolder {
                            appState.refreshWritableStatus(silent: true)
                        }
                    }
                } label: {
                    Label(
                        (isUnmanagedSyncFolder || appState.needsApplePhotosAuthorization)
                            ? TroveL10n.t("icloud.ui.s2.btn.recheck", fallback: "重新检测")
                            : TroveL10n.t("icloud.ui.s2.btn.sync_now", fallback: "立即同步"),
                        systemImage: "arrow.clockwise"
                    )
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                if !isUnmanagedSyncFolder && !appState.isApplePhotosLibrary {
                    Button(
                        appState.isCloudSyncPaused
                            ? TroveL10n.t("icloud.ui.s2.btn.resume", fallback: "继续")
                            : TroveL10n.t("icloud.ui.s2.btn.pause", fallback: "暂停")
                    ) {
                        appState.togglePauseCloudSync()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                Spacer()

                Button(TroveL10n.t("icloud.ui.s2.btn.sync_settings", fallback: "同步设置…")) {
                    onDismiss()
                    appState.openSettings(tab: .sync)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
        }
        .padding(14)
        .frame(width: 320)
    }

    @ViewBuilder
    private func thirdPartyCloudSection(hasConflict: Bool) -> some View {
        let providerName = appState.cloudProviderName.isEmpty
            ? TroveL10n.t("icloud.ui.s2.provider_fallback", fallback: "第三方云盘")
            : appState.cloudProviderName
        if appState.libraryKind == .troveManaged && !hasConflict {
            if !appState.syncSafeMode {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .top, spacing: 7) {
                        Image(systemName: "exclamationmark.shield.fill")
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .padding(.top, 1)
                        Text(TroveL10n.f("icloud.ui.s2.third_party.wal_desc", fallback: "检测到资源库位于 %@ 同步目录。开启「云同步安全模式」可将 SQLite 切为单文件 DELETE 日志，避免 -wal/-shm 异步上传引发数据库损坏。", providerName))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Button {
                        appState.setSyncSafeMode(true)
                    } label: {
                        Label(TroveL10n.t("icloud.ui.s2.btn.enable_sync_safe", fallback: "开启云同步安全模式"), systemImage: "checkmark.shield.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.orange)
                    .controlSize(.small)
                    .disabled(!appState.isWritable)
                    .help(
                        appState.isWritable
                            ? TroveL10n.f("icloud.ui.s2.btn.enable_sync_safe_help", fallback: "切换为单文件 DELETE 日志以适配 %@ 同步", providerName)
                            : appState.readOnlyReasonMessage
                    )
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.09), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color.orange.opacity(0.26), lineWidth: 0.6)
                )
            } else {
                HStack(alignment: .top, spacing: 7) {
                    Image(systemName: "checkmark.shield.fill")
                        .font(.caption)
                        .foregroundStyle(.green)
                        .padding(.top, 1)
                    Text(TroveL10n.f("icloud.ui.s2.third_party.safe_desc", fallback: "已为 %@ 启用 Sync-Safe 单文件日志保护；云端文件传输由 %@ 客户端负责，Trove 将持续守卫冲突副本。", providerName, providerName))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(9)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.green.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
        } else if appState.libraryKind == .inPlaceFolder && !hasConflict {
            HStack(alignment: .top, spacing: 7) {
                Image(systemName: "folder.badge.gearshape")
                    .font(.caption)
                    .foregroundStyle(.teal)
                    .padding(.top, 1)
                Text(TroveL10n.f("icloud.ui.s2.third_party.inplace_desc", fallback: "原位文件夹位于 %@ 目录中：索引数据库独立存放在本机 Application Support，绝不向同步目录写入私有文件。", providerName))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.teal.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        } else if appState.libraryKind == .eagleLegacy && !hasConflict {
            HStack(alignment: .top, spacing: 7) {
                Image(systemName: "info.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .padding(.top, 1)
                Text(TroveL10n.f("icloud.ui.s2.third_party.eagle_desc", fallback: "当前 Eagle 兼容库位于 %@ 目录中，建议无损迁移为 .trovelib 原生库以启用 Sync-Safe 安全保护。", providerName))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
    }
}

// MARK: - Segmented Local vs Cloud-Only Storage Bar

struct ICloudStorageUsageBar: View {
    let summary: CloudStorageSummary

    private var totalBytes: Int64 {
        max(0, summary.localBytes + summary.cloudOnlyBytes)
    }

    private var localRatio: CGFloat {
        guard totalBytes > 0 else { return 1.0 }
        return CGFloat(min(1.0, max(0.0, Double(summary.localBytes) / Double(totalBytes))))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(TroveL10n.t("icloud.ui.s2.storage.title", fallback: "储存空间分布"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(TroveL10n.f("icloud.ui.s2.storage.total", fallback: "共 %@", TroveFormat.formatStorageBytes(totalBytes, zeroLabel: "0 B")))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            GeometryReader { geo in
                let w = max(20, geo.size.width)
                let localW = totalBytes > 0 ? max(summary.localBytes > 0 ? 4 : 0, w * localRatio) : w
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.accentColor.opacity(0.24))
                    Capsule()
                        .fill(Color.green.opacity(0.82))
                        .frame(width: min(w, localW))
                }
            }
            .frame(height: 6)

            HStack(spacing: 12) {
                HStack(spacing: 4) {
                    Circle().fill(Color.green.opacity(0.82)).frame(width: 6, height: 6)
                    Text(TroveL10n.f("icloud.ui.s2.storage.local_summary", fallback: "本地 %@ 项 · %@", TroveFormat.count(summary.localItemCount), TroveFormat.formatStorageBytes(summary.localBytes, zeroLabel: "0 B")))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                HStack(spacing: 4) {
                    Circle().fill(Color.accentColor.opacity(0.65)).frame(width: 6, height: 6)
                    Text(TroveL10n.f("icloud.ui.s2.storage.cloud_summary", fallback: "仅云端 %@ 项 · %@", TroveFormat.count(summary.cloudOnlyItemCount), TroveFormat.formatStorageBytes(summary.cloudOnlyBytes, zeroLabel: "0 B")))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
        }
    }
}

// MARK: - Single-Item Cloud Status Banner / Card (Used in Inspector)

struct ICloudItemResidencyCard: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var cloudSync: CloudSyncStore
    @ObservedObject private var cloudHydration: ICloudHydrationManager
    let itemId: String
    let itemIdx: UInt32

    init(appState: AppState, itemId: String, itemIdx: UInt32) {
        self.appState = appState
        self._cloudSync = ObservedObject(wrappedValue: appState.cloudSync)
        self._cloudHydration = ObservedObject(wrappedValue: appState.cloudHydration)
        self.itemId = itemId
        self.itemIdx = itemIdx
    }

    var body: some View {
        let res = appState.cloudResidency(forItemId: itemId)
        if appState.supportsCloudHydration || res.isCloudOnly || res.isDownloading || res == .conflicted {
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 7) {
                    Image(systemName: res.sfSymbol)
                        .font(.caption)
                        .foregroundStyle(res.tintColor)
                    Text(res.label)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Spacer(minLength: 4)

                    switch res {
                    case .cloudOnly:
                        Button(TroveL10n.t("icloud.action.download_original", fallback: "下载原文件")) {
                            Task { @MainActor in
                                _ = await appState.hydrateItem(id: itemId)
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.mini)

                    case .downloading:
                        Button(TroveL10n.t("icloud.ui.s2.btn.cancel", fallback: "取消")) {
                            appState.cancelHydration(ids: [itemId])
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)

                    case .downloadedSynced:
                        if appState.libraryKind == .inPlaceFolder && appState.supportsCloudEviction {
                            Button(TroveL10n.t("icloud.ui.s2.btn.free_space", fallback: "释放空间")) {
                                Task { @MainActor in
                                    _ = await appState.evictItems(ids: [itemId])
                                }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                            .help(TroveL10n.t("icloud.ui.s2.btn.free_space_help", fallback: "移除本地原文件副本以节省磁盘空间（保留 iCloud 云端副本）"))
                        }

                    case .conflicted:
                        Button(TroveL10n.t("icloud.ui.s2.btn.resolve_conflict", fallback: "解决冲突…")) {
                            appState.openBatchSheet(.syncConflict)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.red)
                        .controlSize(.mini)

                    default:
                        EmptyView()
                    }
                }

                if case .downloading(let progress) = res {
                    if progress > 0.005 {
                        ProgressView(value: min(1.0, max(0.0, progress)))
                            .progressViewStyle(.linear)
                            .controlSize(.small)
                    } else {
                        ProgressView()
                            .progressViewStyle(.linear)
                            .controlSize(.small)
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(res.tintColor.opacity(0.09), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(res.tintColor.opacity(0.24), lineWidth: 0.6)
            )
        }
    }
}

// MARK: - AppKit Context Menu Helper for Cloud Residency Actions

@MainActor
enum ICloudContextMenuBuilder {
    static func appendCloudSubmenuIfRelevant(
        to menu: NSMenu,
        appState: AppState,
        itemIds: [String],
        target: AnyObject,
        downloadAction: Selector,
        evictAction: Selector,
        resolveConflictAction: Selector
    ) {
        guard appState.supportsCloudHydration || !appState.cloudConflictVersions.isEmpty || appState.hasSyncConflict else {
            return
        }
        guard !itemIds.isEmpty else { return }

        var cloudOnlyCount = 0
        var cloudOnlyBytes: Int64 = 0
        var downloadedCount = 0
        var conflictedCount = 0

        for iid in itemIds {
            switch appState.cloudResidency(forItemId: iid) {
            case .cloudOnly(let bytes):
                cloudOnlyCount += 1
                cloudOnlyBytes += max(0, bytes)
            case .downloadedSynced:
                downloadedCount += 1
            case .conflicted:
                conflictedCount += 1
            default:
                break
            }
        }

        let sub = NSMenu()
        sub.autoenablesItems = false

        let dlTitle: String = {
            if cloudOnlyCount > 0 && cloudOnlyBytes > 0 {
                return TroveL10n.f(
                    "icloud.ui.s2.menu.keep_downloaded_count_bytes",
                    fallback: "保留本地副本（下载 %lld 项 · %@）",
                    cloudOnlyCount,
                    TroveFormat.formatStorageBytes(cloudOnlyBytes)
                )
            }
            if cloudOnlyCount > 0 {
                return TroveL10n.f(
                    "icloud.ui.s2.menu.keep_downloaded_count",
                    fallback: "保留本地副本（下载 %lld 项）",
                    cloudOnlyCount
                )
            }
            return TroveL10n.t("icloud.action.keep_downloaded", fallback: "保留本地副本")
        }()
        let dlItem = sub.addItem(withTitle: dlTitle, action: downloadAction, keyEquivalent: "")
        dlItem.target = target
        dlItem.isEnabled = cloudOnlyCount > 0
        if cloudOnlyCount == 0 {
            dlItem.toolTip = TroveL10n.t("icloud.ui.s2.menu.all_local_tip", fallback: "所选素材均已保留在本地磁盘")
        }

        if appState.libraryKind == .inPlaceFolder && appState.supportsCloudEviction {
            let evictTitle = downloadedCount > 0
                ? TroveL10n.f("icloud.ui.s2.menu.remove_download_count", fallback: "移除本地下载（释放空间）（%lld 项）", downloadedCount)
                : TroveL10n.t("icloud.action.remove_download", fallback: "移除本地下载（释放空间）")
            let evictItem = sub.addItem(withTitle: evictTitle, action: evictAction, keyEquivalent: "")
            evictItem.target = target
            evictItem.isEnabled = downloadedCount > 0
            if downloadedCount == 0 {
                evictItem.toolTip = TroveL10n.t("icloud.ui.s2.menu.evict_only_synced_tip", fallback: "仅已完整上传到 iCloud 的本地副本可安全移除下载")
            }
        }

        if conflictedCount > 0 || appState.hasSyncConflict || !appState.cloudConflictVersions.isEmpty {
            sub.addItem(.separator())
            let confItem = sub.addItem(
                withTitle: TroveL10n.t("icloud.action.resolve_conflict", fallback: "检视并解决冲突…"),
                action: resolveConflictAction,
                keyEquivalent: ""
            )
            confItem.target = target
            confItem.isEnabled = true
        }

        let root = menu.addItem(withTitle: TroveL10n.t("icloud.ui.s2.menu.root_title", fallback: "iCloud 云端存储"), action: nil, keyEquivalent: "")
        root.submenu = sub
    }
}
