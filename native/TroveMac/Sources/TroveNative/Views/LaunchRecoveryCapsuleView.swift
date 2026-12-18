import AppKit
import SwiftUI

/// Crash-loop Safe Recovery Capsule presented when `LaunchSentinel` detects 2 uncleared crashes within 60 seconds.
/// Gives the user calm, non-destructive recovery actions before re-opening the previously active library:
/// 1. Read-only SQLite `PRAGMA quick_check` & WAL health check
/// 2. Verified hot-backup restoration from `STATE_DIR/backups/` & `STATE_DIR/snapshots/`
/// 3. Redacted `.zip` diagnostic bundle export
struct LaunchRecoveryCapsuleView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var sentinel: LaunchSentinel
    let onContinueInSafeMode: () -> Void
    let onAttemptNormalOpen: (String?) -> Void

    @ViewState private var isCheckingSQLite: Bool = false
    @ViewState private var sqliteHealth: TroveDiagnostics.SQLiteHealthSnapshot? = nil
    @ViewState private var backups: [LaunchSentinel.RecoveryBackupEntry] = []
    @ViewState private var pendingRestoreBackup: LaunchSentinel.RecoveryBackupEntry? = nil
    @ViewState private var isRestoringBackup: Bool = false
    @ViewState private var restoreStatusText: String? = nil
    @ViewState private var restoreSucceeded: Bool = false

    private var targetLibraryPath: String? {
        if let skipped = sentinel.skippedLibraryPath, !skipped.isEmpty {
            return skipped
        }
        if !appState.libraryPath.isEmpty {
            return appState.libraryPath
        }
        return appState.recentLibraries.first?.path
    }

    private var targetLibraryKind: LibraryKind? {
        guard let path = targetLibraryPath else { return nil }
        return AppState.detectLibraryKind(path)
    }

    private var targetLibraryDisplayName: String {
        guard let path = targetLibraryPath else {
            return TroveL10n.t("recovery.no_target_library", fallback: "未检测到上次打开的资源库")
        }
        return URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
    }

    private var supportsSQLiteRecovery: Bool {
        guard let kind = targetLibraryKind else { return false }
        return kind == .troveManaged || kind == .inPlaceFolder
    }

    var body: some View {
        VStack(spacing: 0) {
            headerSection
                .padding(.horizontal, 20)
                .padding(.top, 20)
                .padding(.bottom, 14)

            TroveGlassDivider()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let path = targetLibraryPath {
                        skippedLibrarySummaryCard(path: path)
                    }
                    sqliteHealthCard
                    hotBackupRestoreCard
                    diagnosticsExportCard
                }
                .padding(20)
            }

            TroveGlassDivider()

            footerSection
                .padding(.horizontal, 20)
                .padding(.vertical, 14)
        }
        .frame(width: 600, height: 540)
        .onAppear {
            refreshBackups()
            runSQLiteHealthCheck()
        }
        .confirmationDialog(
            TroveL10n.t("recovery.restore.confirm_title", fallback: "确认从热备恢复目录数据库？"),
            isPresented: Binding(
                get: { pendingRestoreBackup != nil },
                set: { if !$0 { pendingRestoreBackup = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let entry = pendingRestoreBackup {
                Button(TroveL10n.t("recovery.restore.confirm_action", fallback: "备份现状并恢复热备"), role: .destructive) {
                    performBackupRestore(entry)
                }
            }
            Button(TroveL10n.t("common.cancel", fallback: "取消"), role: .cancel) {
                pendingRestoreBackup = nil
            }
        } message: {
            if let entry = pendingRestoreBackup {
                Text(
                    TroveL10n.f(
                        "recovery.restore.confirm_message",
                        fallback: "将把「%@」恢复为「%@」的 catalog.sqlite。恢复前会自动将现有数据库另存到 STATE_DIR/backups/，原始媒体文件不会被修改。",
                        entry.fileName,
                        targetLibraryDisplayName
                    )
                )
            }
        }
    }

    // MARK: - Header

    private var headerSection: some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: "shield.lefthalf.filled")
                .font(.system(size: 30, weight: .medium))
                .foregroundStyle(.orange)
                .symbolRenderingMode(.hierarchical)
                .frame(width: 36, height: 36)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(TroveL10n.t("recovery.title", fallback: "安全恢复舱"))
                        .font(.title3.weight(.semibold))
                    AIStatusBadge(
                        TroveL10n.t("recovery.badge.safe_mode", fallback: "安全模式"),
                        style: .warning
                    )
                }

                Text(
                    sentinel.didTriggerCrashLoopRecovery
                        ? TroveL10n.f(
                            "recovery.subtitle.crash_loop",
                            fallback: "检测到 60 秒内连续异常退出 %d 次。Trove 已跳过上次资源库自动加载并暂停后台服务，方便你先体检或恢复热备。",
                            max(2, sentinel.recentCrashCount)
                        )
                        : TroveL10n.t(
                            "recovery.subtitle.manual",
                            fallback: "当前处于安全模式，已跳过资源库自动加载。可在下方执行只读 SQLite 体检、恢复热备或导出脱敏诊断包。"
                        )
                )
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - Skipped Library Banner

    private func skippedLibrarySummaryCard(path: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: targetLibraryKind?.sfSymbol ?? "folder")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 20)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(TroveL10n.t("recovery.target_library_label", fallback: "已跳过的资源库："))
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    Text(targetLibraryDisplayName)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    if let kind = targetLibraryKind {
                        LibraryKindBadge(kind: kind, compact: true)
                    }
                }
                Text(path)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 8)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .troveGlassCard(cornerRadius: TroveGlassTokens.cardRadius)
    }

    // MARK: - Card 1: SQLite Health Check

    private var sqliteHealthCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "stethoscope")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                    .accessibilityHidden(true)
                Text(TroveL10n.t("recovery.sqlite.title", fallback: "SQLite 数据库只读体检"))
                    .font(.headline)
                Spacer()
                sqliteStatusBadge
                Button {
                    runSQLiteHealthCheck()
                } label: {
                    Text(TroveL10n.t("recovery.sqlite.recheck_btn", fallback: "重新体检"))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isCheckingSQLite || targetLibraryPath == nil)
            }

            if isCheckingSQLite {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text(TroveL10n.t("recovery.sqlite.checking", fallback: "正在以只读模式执行 PRAGMA quick_check…"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else if let health = sqliteHealth {
                if !health.applicable {
                    Text(TroveL10n.t("recovery.sqlite.not_applicable", fallback: "当前资源库不是 SQLite 目录引擎（如 Eagle 旧版库），无需 SQLite 体检。"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if !health.dbExists {
                    Text(health.errorMessage ?? TroveL10n.t("recovery.sqlite.missing", fallback: "未找到 catalog.sqlite 文件，可尝试从下方最近热备恢复。"))
                        .font(.caption)
                        .foregroundStyle(.orange)
                } else {
                    HStack(spacing: 16) {
                        metricColumn(
                            label: TroveL10n.t("recovery.sqlite.db_size", fallback: "主库大小"),
                            value: TroveFormat.formatStorageBytes(health.dbSizeBytes)
                        )
                        metricColumn(
                            label: "WAL",
                            value: TroveFormat.formatStorageBytes(health.walSizeBytes)
                        )
                        if let ver = health.userVersion {
                            metricColumn(
                                label: "Schema",
                                value: "v\(ver)"
                            )
                        }
                        if let mode = health.journalMode {
                            metricColumn(
                                label: TroveL10n.t("recovery.sqlite.journal", fallback: "日志模式"),
                                value: mode.uppercased()
                            )
                        }
                    }

                    if let err = health.errorMessage, !err.isEmpty {
                        Text(err)
                            .font(.caption.monospaced())
                            .foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                    } else if !health.quickCheckOK && !health.quickCheckMessages.isEmpty {
                        Text(health.quickCheckMessages.prefix(4).joined(separator: "\n"))
                            .font(.caption.monospaced())
                            .foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        Text(TroveL10n.t("recovery.sqlite.ok_detail", fallback: "PRAGMA quick_check 通过，未发现 B-Tree 页损坏或索引异常。"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            } else {
                Text(TroveL10n.t("recovery.sqlite.idle", fallback: "点按「重新体检」对跳过打开的资源库执行零写入只读诊断。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .troveGlassCard(cornerRadius: TroveGlassTokens.cardRadius)
    }

    @ViewBuilder
    private var sqliteStatusBadge: some View {
        if isCheckingSQLite {
            AIStatusBadge(TroveL10n.t("recovery.sqlite.badge_checking", fallback: "检查中"), style: .neutral)
        } else if let health = sqliteHealth {
            if !health.applicable {
                AIStatusBadge(TroveL10n.t("recovery.sqlite.badge_na", fallback: "不适用"), style: .neutral)
            } else if health.quickCheckOK {
                AIStatusBadge(TroveL10n.t("recovery.sqlite.badge_ok", fallback: "健康"), style: .active)
            } else {
                AIStatusBadge(TroveL10n.t("recovery.sqlite.badge_issue", fallback: "异常"), style: .warning)
            }
        }
    }

    private func metricColumn(label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.tertiary)
            Text(value)
                .font(.caption.weight(.semibold).monospacedDigit())
                .foregroundStyle(.primary)
        }
    }

    // MARK: - Card 2: Hot Backup Restore

    private var hotBackupRestoreCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                    .accessibilityHidden(true)
                Text(TroveL10n.t("recovery.backup.title", fallback: "恢复最近热备"))
                    .font(.headline)
                Spacer()
                Button {
                    refreshBackups()
                } label: {
                    Text(TroveL10n.t("recovery.backup.refresh_btn", fallback: "刷新列表"))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isRestoringBackup)
            }

            if let status = restoreStatusText {
                HStack(spacing: 6) {
                    Image(systemName: restoreSucceeded ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(restoreSucceeded ? .green : .orange)
                        .accessibilityHidden(true)
                    Text(status)
                        .font(.caption)
                        .foregroundStyle(restoreSucceeded ? Color.primary : Color.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    (restoreSucceeded ? Color.green : Color.orange).opacity(0.10),
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                )
            }

            if backups.isEmpty {
                Text(TroveL10n.t("recovery.backup.empty", fallback: "在 STATE_DIR/backups/ 与 snapshots/ 中未找到可用的 SQLite 热备文件。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                VStack(spacing: 6) {
                    ForEach(backups.prefix(5)) { entry in
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(entry.fileName)
                                        .font(.callout.weight(.medium))
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    if entry.matchesTargetLibrary {
                                        AIStatusBadge(
                                            TroveL10n.t("recovery.backup.match_badge", fallback: "匹配当前库"),
                                            style: .accent
                                        )
                                    }
                                }
                                Text(
                                    "\(entry.sourceCategory) · \(TroveFormat.formatStorageBytes(entry.sizeBytes)) · \(entry.modifiedAt.formatted(date: .abbreviated, time: .shortened))"
                                )
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 8)
                            Button {
                                pendingRestoreBackup = entry
                            } label: {
                                Text(TroveL10n.t("recovery.backup.restore_btn", fallback: "恢复此热备…"))
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(!supportsSQLiteRecovery || isRestoringBackup)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .background(
                            TroveGlassTokens.inputWellFill,
                            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                        )
                    }
                }
            }
        }
        .padding(14)
        .troveGlassCard(cornerRadius: TroveGlassTokens.cardRadius)
    }

    // MARK: - Card 3: Redacted Diagnostics Export

    private var diagnosticsExportCard: some View {
        HStack(spacing: 12) {
            Image(systemName: "doc.zipper")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(Color.accentColor)
                .frame(width: 24)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(TroveL10n.t("recovery.diag.title", fallback: "导出脱敏诊断包 (.zip)"))
                    .font(.headline)
                Text(TroveL10n.t("recovery.diag.desc", fallback: "打包近期 Trove 崩溃报告、SQLite 体检结果与轮转日志，已自动抹除用户名、资源库路径与令牌。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 8)

            Button {
                TroveDiagnostics.shared.presentExportDiagnosticsPanel(appState: appState)
            } label: {
                Text(TroveL10n.t("recovery.diag.export_btn", fallback: "导出诊断包…"))
            }
            .buttonStyle(.bordered)
            .controlSize(.regular)
        }
        .padding(14)
        .troveGlassCard(cornerRadius: TroveGlassTokens.cardRadius)
    }

    // MARK: - Footer

    private var footerSection: some View {
        HStack(spacing: 10) {
            Button(TroveL10n.t("recovery.action.continue_safe_mode", fallback: "以安全模式继续")) {
                onContinueInSafeMode()
            }
            .keyboardShortcut(.cancelAction)
            .buttonStyle(.bordered)

            Spacer()

            Button(TroveL10n.t("recovery.action.open_normally", fallback: "尝试正常打开资源库")) {
                onAttemptNormalOpen(targetLibraryPath)
            }
            .buttonStyle(.borderedProminent)
            .disabled(isRestoringBackup)
        }
    }

    // MARK: - Actions

    private func refreshBackups() {
        let lp = targetLibraryPath
        Task.detached(priority: .userInitiated) {
            let found = LaunchSentinel.discoverRecentHotBackups(forLibraryPath: lp, limit: 12)
            await MainActor.run {
                backups = found
            }
        }
    }

    private func runSQLiteHealthCheck() {
        guard let path = targetLibraryPath, let kind = targetLibraryKind else {
            sqliteHealth = nil
            return
        }
        let libKey = appState.currentVaultLibraryKey
        isCheckingSQLite = true
        Task.detached(priority: .userInitiated) {
            let snap = TroveDiagnostics.inspectSQLiteHealth(
                libraryPath: path,
                libraryKind: kind,
                libraryKey: libKey
            )
            await MainActor.run {
                sqliteHealth = snap
                isCheckingSQLite = false
            }
        }
    }

    private func performBackupRestore(_ entry: LaunchSentinel.RecoveryBackupEntry) {
        guard let path = targetLibraryPath, let kind = targetLibraryKind else { return }
        let libKey = appState.currentVaultLibraryKey
        pendingRestoreBackup = nil
        isRestoringBackup = true
        restoreStatusText = nil

        Task.detached(priority: .userInitiated) {
            let result = LaunchSentinel.restoreHotBackup(
                entry.url,
                toLibraryPath: path,
                libraryKind: kind,
                libraryKey: libKey
            )
            await MainActor.run {
                isRestoringBackup = false
                switch result {
                case .success(let outcome):
                    sqliteHealth = outcome.postRestoreHealth
                    restoreSucceeded = outcome.postRestoreHealth.quickCheckOK
                    if let safety = outcome.safetyBackupURL {
                        restoreStatusText = TroveL10n.f(
                            "recovery.restore.success_with_safety",
                            fallback: "已恢复「%@」（原数据库已备份为 %@），现在可尝试正常打开资源库。",
                            entry.fileName,
                            safety.lastPathComponent
                        )
                    } else {
                        restoreStatusText = TroveL10n.f(
                            "recovery.restore.success",
                            fallback: "已恢复「%@」，现在可尝试正常打开资源库。",
                            entry.fileName
                        )
                    }
                    refreshBackups()
                case .failure(let err):
                    restoreSucceeded = false
                    restoreStatusText = err.localizedDescription
                }
            }
        }
    }
}
