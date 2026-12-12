import AppKit
import Foundation
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Dedicated macOS Settings Tab: iCloud & Sync Health Dashboard (`SettingsTab.sync`)

struct ICloudSettingsTab: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var hydration: ICloudHydrationManager
    @ObservedObject private var kvs: ICloudKVSBridge

    @ViewState private var localFreeSpaceText: String = "—"
    @ViewState private var backupExclusionVerified: Bool = true
    @ViewState private var statusBanner: String? = nil
    @ViewState private var showEvictAllConfirmAlert: Bool = false

    init(appState: AppState) {
        self.appState = appState
        self._hydration = ObservedObject(wrappedValue: appState.cloudHydration)
        self._kvs = ObservedObject(wrappedValue: appState.cloudKVS)
    }

    private var entitlements: ICloudEntitlementsSnapshot {
        ICloudEntitlements.current
    }

    private var hasConflict: Bool {
        appState.hasSyncConflict || !appState.cloudConflictVersions.isEmpty
    }

    var body: some View {
        TroveSettingsPaneShell(tab: .sync) {
            accountAndCapabilitiesSection
            RemoteStorageMountSettingsSection()
            currentLibrarySyncSection
            storageOptimizationSection
            syncHealthAndActivitySection
            preferencesSyncSection
        }
        .onAppear {
            refreshEnvironmentStats()
            appState.refreshCloudStatus(silent: true)
        }
        .alert(TroveL10n.t("icloud.settings.evict_all.title", fallback: "释放全部已上传原文件的本地空间？"), isPresented: $showEvictAllConfirmAlert) {
            Button(TroveL10n.t("common.cancel", fallback: "取消"), role: .cancel) {}
            Button(TroveL10n.t("icloud.settings.evict_all.confirm", fallback: "释放本地副本"), role: .destructive) {
                appState.evictAllUploaded()
                if appState.libraryKind == .troveManaged {
                    statusBanner = TroveL10n.t("icloud.settings.evict_all.banner_pkg", fallback: "已发起释放请求；若系统限制 .trovelib 包内逐项移除，请在 Finder 右键资源库包选择「移除下载项」。")
                } else {
                    statusBanner = TroveL10n.t("icloud.settings.evict_all.banner_ok", fallback: "已发起释放全部已上传原文件的本地副本请求")
                }
            }
        } message: {
            Text(
                appState.libraryKind == .troveManaged
                    ? TroveL10n.t("icloud.settings.evict_all.msg_pkg", fallback: "仅会释放已完整上传到 iCloud 的媒体原文件本地副本（核心库索引永不被移除），后续查看时可随时按需重新下载。注：macOS 系统可能限制对 .trovelib 资源库包内单个文件执行逐项移除。")
                    : TroveL10n.t("icloud.settings.evict_all.msg_inplace", fallback: "仅会释放已完整上传到 iCloud 的原文件本地副本，云端文件保持完整，后续查看或导出时可随时按需重新下载。")
            )
        }
    }

    // MARK: - 1. iCloud Account & Dual-Tier Runtime Capabilities

    private var accountAndCapabilitiesSection: some View {
        let isSignedIn = appState.cloudProvider.isAccountAvailable
        let rootURL = appState.cloudProvider.cloudDriveRootURL

        return TroveSettingsSection(TroveL10n.t("icloud.settings.sec.account", fallback: "iCloud 账户与能力状态")) {
            TroveSettingsRow(TroveL10n.t("icloud.settings.row.drive_status", fallback: "iCloud Drive 状态")) {
                HStack(spacing: 8) {
                    AIStatusBadge(
                        isSignedIn
                            ? TroveL10n.t("icloud.settings.status.ready", fallback: "已就绪")
                            : TroveL10n.t("icloud.settings.status.not_signed_in", fallback: "未登录或未开启"),
                        style: isSignedIn ? .active : .warning
                    )
                    if let rootURL {
                        TroveGlassPillButton(title: TroveL10n.t("icloud.settings.action.open_finder", fallback: "在 Finder 打开"), style: .subtle, compact: true) {
                            NSWorkspace.shared.activateFileViewerSelecting([rootURL])
                        }
                    }
                }
            }

            if let rootURL {
                TroveSettingsRowDivider()
                TroveSettingsRow(TroveL10n.t("icloud.settings.row.drive_path", fallback: "云盘路径")) {
                    Text(Self.abbreviatedPath(rootURL.path))
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }

            TroveSettingsRowDivider()

            TroveSettingsRow(TroveL10n.t("icloud.settings.row.local_free_space", fallback: "本地可用空间")) {
                Text(localFreeSpaceText)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            TroveSettingsRowDivider()

            TroveSettingsRow(TroveL10n.t("icloud.settings.row.capabilities", fallback: "同步能力")) {
                AIStatusBadge(
                    entitlements.activeTierSummary,
                    style: entitlements.supportsTierB ? .active : .accent
                )
            }

            Text(entitlements.provisioningStatusText)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 14)
                .padding(.bottom, 11)
        }
    }

    // MARK: - 2. Active Library Sync Mode, Move, Soft Lease & Conflict Center

    private var currentLibrarySyncSection: some View {
        TroveSettingsSection(
            TroveL10n.t("icloud.settings.sec.library_sync", fallback: "当前资源库同步模式与保护"),
            footer: TroveL10n.t("icloud.settings.sec.library_sync_footer", fallback: "云同步安全模式将库索引切为单文件安全写入，避免多文件异步上传导致同步冲突或索引损坏。")
        ) {
            if appState.libHandle == nil {
                Text(TroveL10n.t("icloud.settings.no_library_hint", fallback: "当前未打开资源库。新建或打开位于 iCloud Drive 的 .trovelib 或原位文件夹即可自动启用云同步协同。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
            } else {
                TroveSettingsRow(TroveL10n.t("icloud.settings.row.current_library", fallback: "当前资源库")) {
                    HStack(spacing: 6) {
                        Text(appState.libraryName)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        LibraryKindBadge(kind: appState.libraryKind, compact: true)
                        if appState.isICloudLibrary {
                            AIStatusBadge("iCloud Drive", style: .accent)
                        }
                    }
                }

                if appState.libraryKind == .troveManaged {
                    let syncSafeDisabled = hasConflict || !appState.isWritable
                    TroveSettingsRowDivider()

                    HStack(alignment: .center, spacing: 12) {
                        HStack(spacing: 6) {
                            Text(TroveL10n.t("icloud.settings.sync_safe.title", fallback: "云同步安全模式（Sync-Safe）"))
                                .font(.system(size: 13))
                            if appState.isCloudSyncedPath && !appState.syncSafeMode {
                                AIStatusBadge(TroveL10n.t("icloud.settings.badge.recommended", fallback: "建议开启"), style: .warning)
                            } else if appState.syncSafeMode {
                                AIStatusBadge(TroveL10n.t("icloud.settings.badge.enabled", fallback: "已开启"), style: .active)
                            }
                        }
                        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

                        Toggle(
                            "",
                            isOn: Binding(
                                get: { appState.syncSafeMode },
                                set: { appState.setSyncSafeMode($0) }
                            )
                        )
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .troveNoFocusRing()
                        .disabled(syncSafeDisabled)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .frame(minHeight: 40)
                    .contentShape(Rectangle())
                    .opacity(syncSafeDisabled ? 0.55 : 1.0)
                    .help(syncSafeDisabled ? appState.readOnlyReasonMessage : TroveL10n.t("icloud.settings.sync_safe.help", fallback: "切换单文件云同步安全模式或本地高性能模式"))

                    TroveSettingsRowDivider()

                    SettingsToggleRow(
                        title: TroveL10n.t("icloud.settings.auto_sync_safe", fallback: "在 iCloud Drive 新建或打开 .trovelib 时自动开启安全模式"),
                        isOn: Binding(
                            get: { appState.cloudSyncPolicy.autoSyncSafeOnICloud },
                            set: { next in
                                appState.updateCloudSyncPolicy { $0.autoSyncSafeOnICloud = next }
                            }
                        )
                    )

                    TroveSettingsRowDivider()

                    HStack(spacing: 8) {
                        TroveGlassPillButton(
                            title: appState.isICloudLibrary
                                ? TroveL10n.t("icloud.action.move_to_local", fallback: "移回本地磁盘…")
                                : TroveL10n.t("icloud.action.move_to_icloud", fallback: "移至 iCloud Drive…"),
                            systemImage: appState.isICloudLibrary ? "internaldrive" : "icloud.and.arrow.up",
                            style: .subtle,
                            isDisabled: hasConflict,
                            compact: true
                        ) {
                            openMainWindowAndPresent(.cloudMove)
                        }
                        Spacer()
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                } else if appState.libraryKind == .inPlaceFolder {
                    TroveSettingsRowDivider()
                    Text(TroveL10n.t("icloud.settings.inplace_note", fallback: "原位文件夹不会向源目录写入私有文件：库索引独立保存在本机应用支持目录，媒体文件随 iCloud Drive 自动同步与按需下载，可选开启 XMP 旁车互通元数据。"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                }

                // Multi-device Soft Lease Status
                if appState.isICloudLibrary && appState.libraryKind == .troveManaged {
                    TroveSettingsRowDivider()
                    if let peer = appState.cloudSoftLeasePeer {
                        TroveSettingsInlineNotice(
                            icon: "lock.icloud.fill",
                            tint: .orange,
                            message: TroveL10n.f("icloud.settings.lease.peer_editing", fallback: "多机写入保护：「%@」正在编辑。为防止并发写入产生冲突，本机已暂切只读。", peer.hostName)
                        ) {
                            TroveGlassPillButton(
                                title: TroveL10n.t("icloud.action.take_over_lease", fallback: "接管写入"),
                                style: .subtle,
                                compact: true
                            ) {
                                appState.takeOverCloudSoftLease()
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                    } else if appState.isWritable {
                        TroveSettingsRow(TroveL10n.t("icloud.settings.lease.row", fallback: "多设备写入保护")) {
                            Text(TroveL10n.f("icloud.settings.lease.held_local", fallback: "本机持有写入保护（%@）", appState.cloudSoftLease.hostName))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        TroveSettingsRow(TroveL10n.t("icloud.settings.lease.row", fallback: "多设备写入保护")) {
                            Text(TroveL10n.t("icloud.settings.lease.readonly", fallback: "只读保护中（未持有写入权限）"))
                                .font(.caption)
                                .foregroundStyle(.orange)
                                .help(appState.readOnlyReasonMessage)
                        }
                    }
                }

                // Conflict Center Row
                if hasConflict {
                    TroveSettingsInlineNotice(
                        icon: "exclamationmark.triangle.fill",
                        tint: .red,
                        message: TroveL10n.f("icloud.settings.conflict.notice", fallback: "检测到 %d 处同步冲突，已锁定只读保护。", max(1, appState.syncConflictFiles.count + appState.cloudConflictVersions.count))
                    ) {
                        TroveGlassPillButton(
                            title: TroveL10n.t("icloud.action.resolve_conflict", fallback: "检视并解决冲突…"),
                            style: .destructive,
                            compact: true
                        ) {
                            openMainWindowAndPresent(.syncConflict)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.bottom, 12)
                }
            }
        }
    }

    // MARK: - 3. "Optimize Mac Storage" & On-Demand Hydration

    private var storageOptimizationSection: some View {
        let sum = appState.cloudStorageSummary

        return TroveSettingsSection(
            TroveL10n.t("icloud.settings.sec.storage", fallback: "优化 Mac 储存空间与按需下载"),
            footer: TroveL10n.t("icloud.settings.sec.storage_footer", fallback: "释放本地空间前会校验文件已完整上传至 iCloud，核心库索引永不被移除。")
        ) {
            if appState.libHandle != nil && appState.isICloudLibrary {
                VStack(alignment: .leading, spacing: 10) {
                    ICloudStorageUsageBar(summary: sum)

                    HStack(spacing: 8) {
                        TroveGlassPillButton(
                            title: TroveL10n.f("icloud.settings.action.keep_all_local", fallback: "全部保留本地副本 (%@)", TroveFormat.count(appState.cloudOnlyCount)),
                            systemImage: "icloud.and.arrow.down",
                            style: .subtle,
                            isDisabled: appState.cloudOnlyCount == 0 || hydration.isHydrating,
                            compact: true
                        ) {
                            appState.hydrateAllCloudOnly()
                        }

                        if appState.libraryKind == .inPlaceFolder && !appState.isApplePhotosLibrary {
                            TroveGlassPillButton(
                                title: TroveL10n.t("icloud.settings.action.evict_uploaded", fallback: "释放已上传原文件空间"),
                                systemImage: "icloud.slash",
                                style: .subtle,
                                isDisabled: sum.localItemCount == 0 || hydration.isHydrating,
                                compact: true
                            ) {
                                showEvictAllConfirmAlert = true
                            }
                        }

                        Spacer()
                    }

                    if appState.libraryKind == .troveManaged {
                        HStack(alignment: .top, spacing: 6) {
                            Image(systemName: "info.circle")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .padding(.top, 1)
                            Text(TroveL10n.t("icloud.settings.pkg_evict_note", fallback: "说明：macOS 系统限制对 .trovelib 软件包内的单个文件执行按项移除下载；如需释放整个资源库的本地空间，可在 Finder 右键该 .trovelib 文件选择「移除下载项」。"))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    } else if appState.isApplePhotosLibrary {
                        HStack(alignment: .top, spacing: 6) {
                            Image(systemName: "info.circle")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .padding(.top, 1)
                            Text(TroveL10n.t("icloud.settings.apple_photos_note", fallback: "说明：Apple 照片的本地空间优化由系统「照片」应用统一管理，请在系统照片设置中开启「优化 Mac 储存空间」。"))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)

                TroveSettingsRowDivider()
            }

            SettingsToggleRow(
                title: TroveL10n.t("icloud.settings.toggle.auto_hydrate_lightbox", fallback: "在灯箱打开仅云端素材时自动下载原文件"),
                isOn: Binding(
                    get: { appState.cloudSyncPolicy.autoHydrateOnLightbox },
                    set: { next in appState.updateCloudSyncPolicy { $0.autoHydrateOnLightbox = next } }
                )
            )

            TroveSettingsRowDivider()

            SettingsToggleRow(
                title: TroveL10n.t("icloud.settings.toggle.skip_ai_cloud_only", fallback: "后台 AI 索引自动跳过仅云端素材"),
                subtitle: TroveL10n.t("icloud.settings.toggle.skip_ai_cloud_only_sub", fallback: "避免后台批量索引触发大量 iCloud 下载"),
                isOn: Binding(
                    get: { appState.cloudSyncPolicy.skipCloudOnlyInBackgroundAI },
                    set: { next in appState.updateCloudSyncPolicy { $0.skipCloudOnlyInBackgroundAI = next } }
                )
            )

            TroveSettingsRowDivider()

            SettingsToggleRow(
                title: TroveL10n.t("icloud.settings.toggle.skip_neighbor_preload", fallback: "灯箱相邻预加载跳过仅云端原图"),
                isOn: Binding(
                    get: { appState.cloudSyncPolicy.skipCloudOnlyInNeighborPreload },
                    set: { next in appState.updateCloudSyncPolicy { $0.skipCloudOnlyInNeighborPreload = next } }
                )
            )

            TroveSettingsRowDivider()

            SettingsToggleRow(
                title: TroveL10n.t("icloud.settings.toggle.sync_previews", fallback: "跨 Mac 同步轻量预览缩略图"),
                subtitle: TroveL10n.t("icloud.settings.toggle.sync_previews_sub", fallback: "随资源库包同步，其他 Mac 无需下载原图即可浏览"),
                isOn: Binding(
                    get: { appState.cloudSyncPolicy.syncLightweightPreviews },
                    set: { next in appState.updateCloudSyncPolicy { $0.syncLightweightPreviews = next } }
                )
            )

            TroveSettingsRowDivider()

            TroveSettingsRow(TroveL10n.t("icloud.settings.row.backup_exclusion", fallback: "本地缓存备份排除")) {
                HStack(spacing: 8) {
                    AIStatusBadge(
                        backupExclusionVerified
                            ? TroveL10n.t("icloud.settings.badge.backup_excluded", fallback: "已排除云备份")
                            : TroveL10n.t("icloud.settings.badge.backup_needs_refresh", fallback: "需刷新标记"),
                        style: backupExclusionVerified ? .active : .warning
                    )
                    TroveGlassPillButton(title: TroveL10n.t("icloud.settings.action.reverify", fallback: "重新验证"), style: .subtle, compact: true) {
                        TrovePaths.applyBackupExclusionsIfNeeded(force: true)
                        let verified = Self.checkStateDirBackupExclusions()
                        backupExclusionVerified = verified
                        statusBanner = verified
                            ? TroveL10n.t("icloud.settings.backup.verified_ok", fallback: "已确认本地缩略图、AI 模型与索引缓存均已排除于 iCloud 与时间机器备份之外")
                            : TroveL10n.t("icloud.settings.backup.verified_fail", fallback: "部分本地缓存目录未能写入排除备份标记，请检查文件系统权限")
                    }
                }
            }
        }
    }

    // MARK: - 4. Sync Health & Diagnostics Feed

    private var syncHealthAndActivitySection: some View {
        TroveSettingsSection(TroveL10n.t("icloud.settings.sec.health", fallback: "同步活动与诊断")) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    TroveGlassPillButton(
                        title: TroveL10n.t("icloud.settings.action.check_now", fallback: "立即同步检查"),
                        systemImage: "arrow.clockwise",
                        style: .subtle,
                        isDisabled: appState.libHandle == nil,
                        compact: true
                    ) {
                        appState.refreshCloudStatus(silent: false)
                        statusBanner = TroveL10n.t("icloud.settings.status.refreshed", fallback: "已刷新 iCloud 状态与云端占位统计")
                    }

                    TroveGlassPillButton(
                        title: appState.isCloudSyncPaused
                            ? TroveL10n.t("icloud.settings.action.resume_check", fallback: "继续后台检查")
                            : TroveL10n.t("icloud.settings.action.pause_check", fallback: "暂停同步检查"),
                        style: .subtle,
                        isDisabled: appState.libHandle == nil,
                        compact: true
                    ) {
                        appState.togglePauseCloudSync()
                    }

                    Spacer()

                    TroveGlassPillButton(title: TroveL10n.t("icloud.settings.action.export_diag", fallback: "导出同步诊断…"), style: .subtle, compact: true) {
                        if let url = appState.exportSyncDiagnostics() {
                            statusBanner = TroveL10n.f("icloud.settings.status.diag_exported", fallback: "已导出同步诊断日志：%@", url.lastPathComponent)
                        }
                    }
                }

                if let banner = statusBanner, !banner.isEmpty {
                    Text(banner)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if appState.cloudSyncLogs.isEmpty {
                    Text(TroveL10n.t("icloud.settings.logs.empty", fallback: "暂无近期云同步活动记录。"))
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                } else {
                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(Array(appState.cloudSyncLogs.suffix(8).reversed())) { entry in
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Circle()
                                    .fill(Self.logDotColor(for: entry.level))
                                    .frame(width: 5, height: 5)
                                Text(Self.shortTime(entry.timestamp))
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.tertiary)
                                Text(entry.message)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                                Spacer(minLength: 0)
                            }
                        }
                    }
                    .padding(10)
                    .troveRecessedWell(cornerRadius: 8)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
    }

    // MARK: - 5. Preferences & Workspace Sync (Dual-Tier)

    private var preferencesSyncSection: some View {
        TroveSettingsSection(
            TroveL10n.t("icloud.settings.sec.prefs_sync", fallback: "跨 Mac 偏好配置同步"),
            footer: TroveL10n.t("icloud.settings.sec.prefs_sync_footer", fallback: "便携偏好文件可存放于 iCloud Drive，可在多台 Mac 之间同步外观、语言、画布选项、预览方式与云同步策略。")
        ) {
            if entitlements.supportsTierB || kvs.isKVSEnabled {
                TroveSettingsRow(TroveL10n.t("icloud.settings.row.kvs_auto", fallback: "iCloud 偏好自动同步"), subtitle: kvs.statusDescription) {
                    AIStatusBadge(TroveL10n.t("icloud.settings.badge.enabled_active", fallback: "已启用"), style: .active)
                }

                TroveSettingsRowDivider()
            }

            HStack(spacing: 8) {
                if kvs.isKVSEnabled {
                    TroveGlassPillButton(title: TroveL10n.t("icloud.settings.action.push_prefs", fallback: "推送偏好到 iCloud"), style: .subtle, compact: true) {
                        let ok = kvs.pushPreferencesToKVSIfEntitled(from: appState)
                        statusBanner = ok
                            ? TroveL10n.t("icloud.settings.status.push_ok", fallback: "已推送当前界面与浏览偏好到 iCloud")
                            : TroveL10n.t("icloud.settings.status.push_fail", fallback: "推送偏好失败")
                    }

                    TroveGlassPillButton(title: TroveL10n.t("icloud.settings.action.pull_prefs", fallback: "从 iCloud 拉取偏好"), style: .subtle, compact: true) {
                        let ok = kvs.pullPreferencesFromKVSIfEntitled(into: appState)
                        statusBanner = ok
                            ? TroveL10n.t("icloud.settings.status.pull_ok", fallback: "已应用来自 iCloud 的偏好配置")
                            : TroveL10n.t("icloud.settings.status.pull_empty", fallback: "云端暂无可应用的偏好配置")
                    }
                }

                TroveGlassPillButton(title: TroveL10n.t("icloud.settings.action.export_prefs", fallback: "导出便携偏好到 iCloud…"), style: .subtle, compact: true) {
                    exportPortablePreferencesPanel()
                }

                TroveGlassPillButton(title: TroveL10n.t("icloud.settings.action.import_prefs", fallback: "导入便携偏好…"), style: .subtle, compact: true) {
                    importPortablePreferencesPanel()
                }

                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
    }

    // MARK: - Helpers

    private func refreshEnvironmentStats() {
        let probeURL = appState.libraryPath.isEmpty
            ? FileManager.default.homeDirectoryForCurrentUser
            : URL(fileURLWithPath: appState.libraryPath)
        if let vals = try? probeURL.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let bytes = vals.volumeAvailableCapacityForImportantUsage
        {
            localFreeSpaceText = TroveFormat.formatStorageBytes(bytes)
        }
        backupExclusionVerified = Self.checkStateDirBackupExclusions()
    }

    private static func checkStateDirBackupExclusions() -> Bool {
        let root = TrovePaths.stateRoot().standardizedFileURL
        let fm = FileManager.default
        for name in TrovePaths.backupExcludedSubdirectoryNames {
            let subURL = root.appendingPathComponent(name, isDirectory: true)
            guard fm.fileExists(atPath: subURL.path) else { continue }
            let vals = try? subURL.resourceValues(forKeys: [.isExcludedFromBackupKey])
            if vals?.isExcludedFromBackup != true {
                return false
            }
        }
        return true
    }

    private func openMainWindowAndPresent(_ route: BatchSheetRoute) {
        appState.openBatchSheet(route)
        TroveSettingsHelpers.bringMainLibraryWindowToFront()
    }

    private func exportPortablePreferencesPanel() {
        let initialDir = kvs.defaultPortablePresetURL(provider: appState.cloudProvider)?.deletingLastPathComponent()
        guard let dst = TroveFilePanel.saveFile(
            title: TroveL10n.t("icloud.settings.panel.export_prefs_title", fallback: "导出 Trove 便携偏好配置"),
            defaultName: "TrovePreferences.json",
            allowedContentTypes: [.json],
            initialDirectory: initialDir
        ) else { return }
        statusBanner = TroveL10n.t("icloud.settings.status.exporting_prefs", fallback: "正在保存便携偏好…")
        Task { @MainActor in
            do {
                try await kvs.exportPortablePresetAsync(from: appState, to: dst)
                statusBanner = TroveL10n.f("icloud.settings.status.export_prefs_ok", fallback: "已导出便携偏好：%@", dst.lastPathComponent)
            } catch {
                statusBanner = TroveL10n.f("icloud.settings.status.export_prefs_fail", fallback: "导出失败：%@", error.localizedDescription)
            }
        }
    }

    private func importPortablePreferencesPanel() {
        let initialDir: URL? = kvs.defaultPortablePresetURL(provider: appState.cloudProvider)
            .map { $0.deletingLastPathComponent() }
            .flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
        guard let src = TroveFilePanel.chooseFile(
            title: TroveL10n.t("icloud.settings.panel.import_prefs_title", fallback: "导入 Trove 便携偏好配置"),
            allowedContentTypes: [.json],
            initialDirectory: initialDir
        ) else { return }
        statusBanner = TroveL10n.t("icloud.settings.status.importing_prefs", fallback: "正在读取便携偏好…")
        Task { @MainActor in
            do {
                try await kvs.importPortablePresetAsync(from: src, into: appState)
                statusBanner = TroveL10n.f("icloud.settings.status.import_prefs_ok", fallback: "已导入并应用偏好配置：%@", src.lastPathComponent)
            } catch {
                statusBanner = TroveL10n.f("icloud.settings.status.import_prefs_fail", fallback: "导入失败：%@", error.localizedDescription)
            }
        }
    }

    private static func abbreviatedPath(_ path: String) -> String {
        TroveViewFormatters.abbreviatedPath(path)
    }

    private static func logDotColor(for level: String) -> Color {
        switch level.lowercased() {
        case "error": return .red
        case "warn", "warning": return .orange
        default: return .green
        }
    }

    @MainActor
    private static func shortTime(_ date: Date) -> String {
        TroveViewFormatters.shortTime(date)
    }
}
