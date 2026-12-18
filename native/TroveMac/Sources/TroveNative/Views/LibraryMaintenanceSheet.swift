import AppKit
import SwiftUI

struct LibraryMaintenanceSheet: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var libraryOps: LibraryOperationsController
    @Environment(\.dismiss) private var dismiss

    init(appState: AppState) {
        self.appState = appState
        self._libraryOps = ObservedObject(wrappedValue: appState.libraryOps)
    }

    @ViewState private var showEmptyTrashConfirm: Bool = false
    @ViewState private var showClearPhotosLedgerConfirm: Bool = false
    @ViewState private var relinkRoot: URL?
    @ViewState private var pendingRestoreSnapshotPath: String? = nil
    @ViewState private var pendingRestoreSnapshotName: String = ""
    @ViewState private var ignoreGlobsDraft: String = ""
    @ViewState private var isSavingIgnoreGlobs: Bool = false
    @ViewState private var applePhotosLedgerCount: Int = 0
    @ViewState private var isRunningHealthCheck: Bool = false
    @ViewState private var healthCheckResult: LibraryHealthCheckResult? = nil
    @ViewState private var isCompactingLibrary: Bool = false
    @ViewState private var compactResult: LibraryCompactResult? = nil

    private var missingEntries: [MissingItemEntry] { libraryOps.missingEntries }
    private var isLoadingMissing: Bool { libraryOps.isLoadingMissing }
    private var isRelinking: Bool { libraryOps.isRelinkingMissing }
    private var isCreatingSnapshot: Bool { libraryOps.isCreatingSnapshot }
    private var isLoadingSnapshots: Bool { libraryOps.isLoadingSnapshots }
    private var isRestoringSnapshot: Bool { libraryOps.isRestoringSnapshot }
    private var snapshotEntries: [AppState.ManagedSnapshotEntry] { libraryOps.snapshotEntries }
    private var isEmptyingTrash: Bool { libraryOps.isEmptyingTrash }
    private var lastSnapshot: LibrarySnapshotResult? { libraryOps.lastSnapshot }
    private var feedbackText: String? { libraryOps.maintenanceFeedback }
    private var feedbackIsWarning: Bool { libraryOps.maintenanceFeedbackIsWarning }

    private var supportsNativeMaintenance: Bool {
        appState.libraryKind != .eagleLegacy
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if !appState.isWritable {
                        AIWarningBanner(appState.readOnlyReasonMessage)
                    }

                    if let msg = feedbackText {
                        feedbackBanner(msg, isWarning: feedbackIsWarning)
                    }

                    if supportsNativeMaintenance {
                        databaseHealthAndCompactCard
                    }
                    snapshotCard
                    if appState.isInPlaceLibrary && !appState.isApplePhotosLibrary {
                        inPlaceIgnoreGlobsCard
                    }
                    missingFilesCard
                    if appState.libraryKind == .troveManaged && !appState.isApplePhotosLibrary && applePhotosLedgerCount > 0 {
                        applePhotosLedgerCard
                    }
                    trashMaintenanceCard
                }
                .padding(20)
            }

            Divider()
            HStack {
                Text(TroveL10n.f(
                    "maint.s2.footer.summary",
                    fallback: "库类型：%@ · 有效素材 %@ 项",
                    appState.libraryKind.displayName,
                    TroveFormat.count(appState.aliveCount)
                ))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer()
                Button(TroveL10n.t("maint.s2.common.done", fallback: "完成")) {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .frame(width: 720, height: 640)
        .sheet(isPresented: Binding(get: { relinkRoot != nil }, set: { if !$0 { relinkRoot = nil } })) {
            if let root = relinkRoot { MissingRelinkReview(appState: appState, root: root) }
        }
        .onAppear {
            if !libraryOps.isLoadingMissing && libraryOps.missingEntries.isEmpty {
                refreshMissingList()
            }
            if supportsNativeMaintenance {
                libraryOps.refreshSnapshotList(appState: appState)
            }
            if appState.isInPlaceLibrary && !appState.isApplePhotosLibrary {
                ignoreGlobsDraft = appState.currentInPlaceIgnoreGlobs().joined(separator: "\n")
            }
            if appState.libraryKind == .troveManaged && !appState.isApplePhotosLibrary {
                applePhotosLedgerCount = appState.applePhotosImportedLedgerCount()
            }
        }
        .alert(TroveL10n.t("maint.s2.trash.empty_alert.title", fallback: "确认永久清空废纸篓？"), isPresented: $showEmptyTrashConfirm) {
            Button(TroveL10n.f("maint.s2.trash.empty_alert.confirm_count", fallback: "清空废纸篓 (%lld 项)", appState.deletedCount), role: .destructive) {
                performEmptyTrash()
            }
            Button(TroveL10n.t("maint.s2.common.cancel", fallback: "取消"), role: .cancel) {}
        } message: {
            Text(TroveL10n.f(
                "maint.s2.trash.empty_alert.message",
                fallback: "将清空废纸篓中的 %@ 项素材（原文件会移至库外安全隔离区），操作不可直接撤销。",
                TroveFormat.count(appState.deletedCount)
            ))
        }
        .alert(
            TroveL10n.t("maint.s2.snapshot.restore_alert.title", fallback: "确认从快照恢复数据库？"),
            isPresented: Binding(
                get: { pendingRestoreSnapshotPath != nil },
                set: { if !$0 { pendingRestoreSnapshotPath = nil } }
            )
        ) {
            Button(TroveL10n.t("maint.s2.snapshot.restore_alert.confirm", fallback: "立即恢复并重载"), role: .destructive) {
                if let path = pendingRestoreSnapshotPath {
                    pendingRestoreSnapshotPath = nil
                    libraryOps.startRestoreSnapshot(path: path, appState: appState)
                }
            }
            Button(TroveL10n.t("maint.s2.common.cancel", fallback: "取消"), role: .cancel) {
                pendingRestoreSnapshotPath = nil
            }
        } message: {
            Text(TroveL10n.f(
                "maint.s2.snapshot.restore_alert.message",
                fallback: "将使用快照「%@」替换当前资源库索引数据库。恢复前系统会自动在库外 STATE_DIR/backups/ 目录创建当前数据库的安全热备，恢复后当前窗口将自动重载。",
                pendingRestoreSnapshotName
            ))
        }
        .confirmationDialog(
            TroveL10n.t("maint.s2.photos_ledger.confirm_title", fallback: "确认清空 Apple 照片导入去重记录？"),
            isPresented: $showClearPhotosLedgerConfirm,
            titleVisibility: .visible
        ) {
            Button(TroveL10n.t("maint.s2.photos_ledger.clear_btn", fallback: "清空去重记录"), role: .destructive) {
                if appState.resetApplePhotosImportLedger() {
                    applePhotosLedgerCount = 0
                }
            }
            Button(TroveL10n.t("maint.s2.common.cancel", fallback: "取消"), role: .cancel) {}
        } message: {
            Text(TroveL10n.f(
                "maint.s2.photos_ledger.confirm_msg",
                fallback: "将清除 %@ 条已导入照片的去重记录，且无法撤销。后续从 Apple 照片导入时可能会重新导入相同照片，不影响当前库内已有素材。",
                TroveFormat.count(applePhotosLedgerCount)
            ))
        }
    }

    private var headerBar: some View {
        HStack(spacing: 12) {
            Image(systemName: "wrench.and.screwdriver")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(Color.accentColor)
                .symbolRenderingMode(.hierarchical)

            VStack(alignment: .leading, spacing: 2) {
                Text(TroveL10n.t("maint.s2.header.title", fallback: "库快照与缺失文件修复"))
                    .font(.headline)
                Text(TroveL10n.t("maint.s2.header.subtitle", fallback: "管理 SQLite 一致性热快照备份与恢复，或批量重定位缺失原文件。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Button(TroveL10n.t("maint.s2.header.refresh", fallback: "刷新状态")) {
                appState.refreshSummary()
                refreshMissingList()
                if supportsNativeMaintenance {
                    libraryOps.refreshSnapshotList(appState: appState)
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    // MARK: - Database Health Check & Compact (VACUUM) Card

    private var databaseHealthAndCompactCard: some View {
        AISurfaceCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "stethoscope")
                        .font(.subheadline)
                        .foregroundStyle(Color.accentColor)
                    Text(TroveL10n.t("maint.health_compact.title", fallback: "数据库健康体检与紧凑压缩 (VACUUM)"))
                        .font(.subheadline.weight(.semibold))
                    if let rep = healthCheckResult {
                        AIStatusBadge(
                            rep.ok
                                ? TroveL10n.t("maint.health.ok", fallback: "健康")
                                : TroveL10n.t("maint.health.warn", fallback: "发现异常"),
                            style: rep.ok ? .active : .warning
                        )
                    }
                    Spacer()
                    Button {
                        isRunningHealthCheck = true
                        Task { @MainActor in
                            defer { isRunningHealthCheck = false }
                            healthCheckResult = await appState.runLibraryHealthCheck()
                        }
                    } label: {
                        HStack(spacing: 5) {
                            if isRunningHealthCheck {
                                ProgressView().controlSize(.mini)
                            }
                            Text(TroveL10n.t("maint.health.run_btn", fallback: "运行健康体检"))
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(isRunningHealthCheck || isCompactingLibrary || appState.libHandle == nil)

                    Button {
                        isCompactingLibrary = true
                        Task { @MainActor in
                            defer { isCompactingLibrary = false }
                            compactResult = await appState.compactManagedLibrary()
                        }
                    } label: {
                        HStack(spacing: 5) {
                            if isCompactingLibrary {
                                ProgressView().controlSize(.mini)
                            }
                            Text(TroveL10n.t("maint.compact.run_btn", fallback: "压缩整理 (VACUUM)"))
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(!appState.isWritable || isCompactingLibrary || isRunningHealthCheck || appState.libHandle == nil)
                }

                Text(
                    TroveL10n.t(
                        "maint.health_compact.desc",
                        fallback: "检查 SQLite 完整性、外键约束、孤立媒体文件与云冲突副本；压缩整理可回收空闲页与旧撤销日志空间。"
                    )
                )
                .font(.caption)
                .foregroundStyle(.secondary)

                if let rep = healthCheckResult {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 12) {
                            Text("Schema v\(rep.schemaVersion)")
                            Text("quick_check: \(rep.quickCheckOk ? "OK" : "FAIL")")
                            Text("FK: \(rep.foreignKeyViolations)")
                            Text(TroveL10n.f("maint.health.assets_summary", fallback: "素材 %d · 缺失 %d · 孤立 %d", rep.assetCount, rep.missingAssets, rep.orphanMediaCount))
                        }
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.primary)

                        HStack(spacing: 12) {
                            let dbSizeStr = ByteCountFormatter.string(fromByteCount: Int64(rep.dbSizeBytes), countStyle: .file)
                            let freeSizeStr = ByteCountFormatter.string(fromByteCount: Int64(rep.freelistBytes), countStyle: .file)
                            Text(TroveL10n.f("maint.health.db_size", fallback: "数据库体积 %@（可回收空闲页 %@）", dbSizeStr, freeSizeStr))
                            if !rep.syncConflictFiles.isEmpty {
                                Text(TroveL10n.f("maint.health.conflicts", fallback: "云冲突副本 %d 个", rep.syncConflictFiles.count))
                                    .foregroundStyle(.orange)
                            }
                        }
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)

                        if !rep.quickCheckMessages.isEmpty && !rep.quickCheckOk {
                            Text(rep.quickCheckMessages.prefix(3).joined(separator: "; "))
                                .font(.caption2)
                                .foregroundStyle(.orange)
                                .lineLimit(3)
                        }
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }

                if let cmp = compactResult {
                    let beforeStr = ByteCountFormatter.string(fromByteCount: Int64(cmp.beforeBytes), countStyle: .file)
                    let afterStr = ByteCountFormatter.string(fromByteCount: Int64(cmp.afterBytes), countStyle: .file)
                    let freedStr = ByteCountFormatter.string(fromByteCount: Int64(cmp.freedBytes), countStyle: .file)
                    Text(
                        TroveL10n.f(
                            "maint.compact.result",
                            fallback: "压缩完成：%@ → %@（释放 %@，清理旧撤销记录 %d 条）",
                            beforeStr,
                            afterStr,
                            freedStr,
                            cmp.prunedUndoEntries
                        )
                    )
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.green)
                }
            }
        }
    }

    // MARK: - Snapshot Card

    private var snapshotCard: some View {
        AISurfaceCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "externaldrive.badge.checkmark")
                        .font(.subheadline)
                        .foregroundStyle(Color.accentColor)
                    Text(TroveL10n.t("maint.s2.snapshot.title", fallback: "一致性库快照与恢复"))
                        .font(.subheadline.weight(.semibold))
                    if !snapshotEntries.isEmpty {
                        AIStatusBadge(
                            TroveL10n.f("maint.s2.snapshot.count_badge", fallback: "%lld 份快照", snapshotEntries.count),
                            style: .neutral
                        )
                    }
                    Spacer()
                    Button {
                        chooseAndRestoreExternalSnapshot()
                    } label: {
                        Text(TroveL10n.t("maint.s2.snapshot.restore_external", fallback: "从外部文件恢复…"))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(!supportsNativeMaintenance || !appState.isWritable || isCreatingSnapshot || isRestoringSnapshot || appState.libHandle == nil)

                    Button {
                        chooseAndCreateSnapshot()
                    } label: {
                        Text(TroveL10n.t("maint.s2.snapshot.save_as", fallback: "另存快照到…"))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(!supportsNativeMaintenance || isCreatingSnapshot || isRestoringSnapshot || appState.libHandle == nil)

                    Button {
                        libraryOps.startCreateManagedSnapshot(appState: appState)
                    } label: {
                        HStack(spacing: 5) {
                            if isCreatingSnapshot || isRestoringSnapshot {
                                ProgressView().controlSize(.mini)
                            }
                            Text(isRestoringSnapshot
                                ? TroveL10n.t("maint.s2.snapshot.restoring", fallback: "正在恢复…")
                                : (isCreatingSnapshot
                                    ? TroveL10n.t("maint.s2.snapshot.creating", fallback: "正在生成…")
                                    : TroveL10n.t("maint.s2.snapshot.create", fallback: "创建快照")))
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(!supportsNativeMaintenance || isCreatingSnapshot || isRestoringSnapshot || appState.libHandle == nil)
                }

                Text(
                    supportsNativeMaintenance
                        ? TroveL10n.t("maint.s2.snapshot.desc_native", fallback: "使用 SQLite VACUUM INTO 在线生成独立的一致性数据库快照（存于库外应用数据目录，不阻塞浏览与写入）；恢复前会自动备份当前数据库。")
                        : TroveL10n.t("maint.s2.snapshot.desc_eagle", fallback: "当前为 Eagle 兼容库（.library），一键迁移为 .trovelib 原生库后即可启用 SQLite 一致性热快照与恢复。")
                )
                .font(.caption)
                .foregroundStyle(.secondary)

                if let snap = lastSnapshot {
                    AISurfaceDivider(inset: 0)
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(TroveL10n.f("maint.s2.snapshot.latest", fallback: "最新生成快照 · %@", TroveFormat.bytesU64(snap.bytes)))
                                .font(.caption.weight(.medium))
                            Text(snap.path)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        Spacer()
                        Button(TroveL10n.t("maint.s2.snapshot.reveal_finder", fallback: "在 Finder 中显示")) {
                            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: snap.path)])
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                }

                if supportsNativeMaintenance {
                    AISurfaceDivider(inset: 0)
                    if isLoadingSnapshots && snapshotEntries.isEmpty {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.mini)
                            Text(TroveL10n.t("maint.s2.snapshot.loading_list", fallback: "正在加载历史快照列表…"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } else if snapshotEntries.isEmpty {
                        Text(TroveL10n.t("maint.s2.snapshot.empty", fallback: "暂无托管快照记录，点按「创建快照」即可生成第一份一致性备份。"))
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    } else {
                        LazyVStack(spacing: 6) {
                            ForEach(snapshotEntries.prefix(12)) { entry in
                                HStack(spacing: 8) {
                                    Image(systemName: "clock.arrow.circlepath")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(entry.name)
                                            .font(.caption.weight(.medium))
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                        HStack(spacing: 8) {
                                            Text(TroveFormat.bytesU64(entry.bytes))
                                                .font(.caption2.monospacedDigit())
                                                .foregroundStyle(.secondary)
                                            if entry.mtimeMs > 0 {
                                                Text(TroveViewFormatters.ymdHm(Date(timeIntervalSince1970: Double(entry.mtimeMs) / 1000.0)))
                                                    .font(.caption2.monospacedDigit())
                                                    .foregroundStyle(.tertiary)
                                            }
                                        }
                                    }
                                    Spacer(minLength: 6)
                                    Button {
                                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: entry.path)])
                                    } label: {
                                        Image(systemName: "folder")
                                    }
                                    .buttonStyle(.borderless)
                                    .help(TroveL10n.t("maint.s2.snapshot.reveal_tip", fallback: "在 Finder 中显示快照"))
                                    .accessibilityLabel(TroveL10n.f("maint.s2.snapshot.reveal_a11y", fallback: "在 Finder 中显示快照 %@", entry.name))

                                    Button(TroveL10n.t("maint.s2.snapshot.restore_btn", fallback: "恢复…"), role: .destructive) {
                                        pendingRestoreSnapshotName = entry.name
                                        pendingRestoreSnapshotPath = entry.path
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.mini)
                                    .disabled(!appState.isWritable || isCreatingSnapshot || isRestoringSnapshot)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - Missing Files Card

    private var missingFilesCard: some View {
        AISurfaceCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: missingEntries.isEmpty ? "checkmark.shield" : "exclamationmark.triangle.fill")
                        .font(.subheadline)
                        .foregroundStyle(missingEntries.isEmpty ? Color.green : Color.orange)
                    Text(TroveL10n.t("maint.s2.missing.title", fallback: "缺失文件修复"))
                        .font(.subheadline.weight(.semibold))
                    AIStatusBadge(
                        (isLoadingMissing && missingEntries.isEmpty)
                            ? TroveL10n.t("maint.s2.missing.scanning_badge", fallback: "扫描中…")
                            : (missingEntries.isEmpty
                                ? TroveL10n.t("maint.s2.missing.zero_badge", fallback: "0 项缺失")
                                : TroveL10n.f("maint.s2.missing.count_badge", fallback: "%lld 项缺失", missingEntries.count)),
                        style: (isLoadingMissing && missingEntries.isEmpty)
                            ? .neutral
                            : (missingEntries.isEmpty ? .active : .warning)
                    )
                    Spacer()
                    if !missingEntries.isEmpty {
                        Button {
                            chooseAndAutoRelinkDirectory()
                        } label: {
                            HStack(spacing: 5) {
                                if isRelinking {
                                    ProgressView().controlSize(.mini)
                                }
                                Label(
                                    isRelinking
                                        ? TroveL10n.t("maint.s2.missing.relinking", fallback: "正在自动匹配…")
                                        : TroveL10n.t("delivery.maint.relink", fallback: "查找重连候选…"),
                                    systemImage: "folder.badge.gearshape"
                                )
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(!supportsNativeMaintenance || !appState.isWritable || isRelinking)
                    }
                }

                if isLoadingMissing && missingEntries.isEmpty {
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text(TroveL10n.t("maint.s2.missing.scanning_desc", fallback: "正在后台扫描缺失文件…"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 4)
                } else if missingEntries.isEmpty {
                    Text(TroveL10n.t("maint.s2.missing.all_ok", fallback: "所有已索引素材的原始文件均存在且可访问。"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    if !supportsNativeMaintenance {
                        Text(TroveL10n.t("maint.s2.missing.eagle_unsupported", fallback: "Eagle 兼容库暂不支持库内重定位，请先迁移为 .trovelib 原生库。"))
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }

                    LazyVStack(spacing: 6) {
                        ForEach(missingEntries) { item in
                            HStack(spacing: 10) {
                                Image(systemName: TroveFormat.sfSymbol(forExt: item.ext))
                                    .font(.callout)
                                    .foregroundStyle(.orange)
                                    .frame(width: 20)

                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(item.name)
                                            .font(.callout.weight(.medium))
                                            .lineLimit(1)
                                        if !item.ext.isEmpty {
                                            Text(item.ext.uppercased())
                                                .font(.caption2.monospaced())
                                                .foregroundStyle(.secondary)
                                        }
                                        if item.size > 0 {
                                            Text(TroveFormat.bytes(item.size))
                                                .font(.caption2.monospacedDigit())
                                                .foregroundStyle(.tertiary)
                                        }
                                    }
                                    if !item.expectedPath.isEmpty {
                                        Text(item.expectedPath)
                                            .font(.caption2.monospaced())
                                            .foregroundStyle(.tertiary)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                    }
                                }

                                Spacer(minLength: 8)

                                Button(TroveL10n.t("maint.s2.missing.relink_btn", fallback: "重定位…")) {
                                    chooseAndRelinkSingleItem(item)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .disabled(!supportsNativeMaintenance || !appState.isWritable || isRelinking)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }
                    }
                }
            }
        }
    }

    // MARK: - In-Place Ignore Globs Card

    private var inPlaceIgnoreGlobsCard: some View {
        let presets = ["node_modules", ".git", "build", "dist", "*.tmp", ".DS_Store", "DerivedData"]
        let currentGlobs = ignoreGlobsDraft
            .components(separatedBy: CharacterSet(charactersIn: "\n,，;；"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        return AISurfaceCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "line.3.horizontal.decrease.circle")
                        .font(.subheadline)
                        .foregroundStyle(Color.accentColor)
                    Text(TroveL10n.t("maint.s2.ignore.title", fallback: "原位扫描忽略规则 (ignoreGlobs)"))
                        .font(.subheadline.weight(.semibold))
                    AIStatusBadge(TroveL10n.f("maint.s2.ignore.count_badge", fallback: "%lld 条", currentGlobs.count), style: .neutral)
                    Spacer()
                    Button {
                        saveIgnoreGlobs(currentGlobs)
                    } label: {
                        HStack(spacing: 5) {
                            if isSavingIgnoreGlobs {
                                ProgressView().controlSize(.mini)
                            }
                            Text(isSavingIgnoreGlobs
                                ? TroveL10n.t("maint.s2.ignore.saving", fallback: "保存并扫描中…")
                                : TroveL10n.t("maint.s2.ignore.save_rescan", fallback: "保存并重新扫描"))
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(!appState.isWritable || isSavingIgnoreGlobs)
                }

                Text(TroveL10n.t("maint.s2.ignore.desc", fallback: "每行一条路径或通配符规则（如 node_modules、*.tmp、build/**）。保存后将更新原位索引配置并重新扫描当前目录。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)

                TextEditor(text: $ignoreGlobsDraft)
                    .font(.caption.monospaced())
                    .frame(height: 82)
                    .padding(6)
                    .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.6)
                    )
                    .disabled(!appState.isWritable || isSavingIgnoreGlobs)

                FlowLayout(spacing: 5, lineSpacing: 5) {
                    ForEach(presets, id: \.self) { pat in
                        let exists = currentGlobs.contains(pat)
                        Button {
                            var next = currentGlobs
                            if let idx = next.firstIndex(of: pat) {
                                next.remove(at: idx)
                            } else {
                                next.append(pat)
                            }
                            ignoreGlobsDraft = next.joined(separator: "\n")
                        } label: {
                            HStack(spacing: 3) {
                                Image(systemName: exists ? "checkmark" : "plus")
                                    .font(.system(size: 8.5, weight: .bold))
                                Text(pat)
                                    .font(.caption2.monospaced())
                            }
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(
                                exists ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.05),
                                in: Capsule()
                            )
                            .foregroundStyle(exists ? Color.accentColor : Color.secondary)
                        }
                        .buttonStyle(.plain)
                        .disabled(!appState.isWritable || isSavingIgnoreGlobs)
                    }
                }
            }
        }
    }

    private var applePhotosLedgerCard: some View {
        AISurfaceCard {
            HStack(spacing: 10) {
                Image(systemName: "photo.on.rectangle.angled")
                    .font(.subheadline)
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text(TroveL10n.t("maint.s2.photos_ledger.title", fallback: "Apple 照片导入去重记录"))
                        .font(.subheadline.weight(.semibold))
                    Text(TroveL10n.f(
                        "maint.s2.photos_ledger.desc",
                        fallback: "当前已记录 %@ 项从 Apple 照片导入的素材；如需重新导入已导入过的照片，可清空去重记录。",
                        TroveFormat.count(applePhotosLedgerCount)
                    ))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Button(TroveL10n.t("maint.s2.photos_ledger.clear_btn", fallback: "清空去重记录"), role: .destructive) {
                    showClearPhotosLedgerConfirm = true
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(applePhotosLedgerCount == 0)
            }
        }
    }

    private func saveIgnoreGlobs(_ globs: [String]) {
        guard !isSavingIgnoreGlobs else { return }
        isSavingIgnoreGlobs = true
        Task { @MainActor in
            let ok = await appState.updateInPlaceIgnoreGlobs(globs)
            isSavingIgnoreGlobs = false
            if ok {
                ignoreGlobsDraft = appState.currentInPlaceIgnoreGlobs().joined(separator: "\n")
            }
        }
    }

    // MARK: - Trash Maintenance Card

    private var trashMaintenanceCard: some View {
        AISurfaceCard {
            HStack(spacing: 10) {
                Image(systemName: appState.isInPlaceLibrary ? "eye.slash" : "trash")
                    .font(.subheadline)
                    .foregroundStyle(appState.isInPlaceLibrary ? Color.teal : Color.red)

                VStack(alignment: .leading, spacing: 2) {
                    Text(appState.isInPlaceLibrary
                        ? TroveL10n.t("maint.s2.trash.inplace_title", fallback: "原位隐藏素材（受安全保护）")
                        : TroveL10n.t("maint.s2.trash.title", fallback: "废纸篓清理"))
                        .font(.subheadline.weight(.semibold))
                    Text(
                        appState.isInPlaceLibrary
                            ? TroveL10n.t("maint.s2.trash.inplace_desc", fallback: "原位模式严禁清空废纸篓以保护本地磁盘原文件；如需删除物理文件，请在列表中单独选择移至系统废纸篓。")
                            : TroveL10n.f("maint.s2.trash.desc", fallback: "当前废纸篓包含 %@ 项素材，清空后文件将移至库外隔离区。", TroveFormat.count(appState.deletedCount))
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }

                Spacer(minLength: 8)

                if !appState.isInPlaceLibrary {
                    Button(TroveL10n.t("maint.s2.trash.empty_btn", fallback: "清空废纸篓…"), role: .destructive) {
                        showEmptyTrashConfirm = true
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(!appState.isWritable || appState.deletedCount == 0 || isEmptyingTrash)
                }
            }
        }
    }

    private func feedbackBanner(_ message: String, isWarning: Bool) -> some View {
        TroveFeedbackBanner(message: message, isWarning: isWarning) {
            libraryOps.maintenanceFeedback = nil
        }
    }

    // MARK: - Actions

    private func refreshMissingList() {
        libraryOps.refreshMissingList(appState: appState)
    }

    private func chooseAndCreateSnapshot() {
        let safeLib = appState.libraryName.replacingOccurrences(of: "/", with: "_")
        guard let dst = TroveFilePanel.saveFile(
            message: TroveL10n.t("maint.s2.panel.save_snapshot.msg", fallback: "选择一致性快照保存位置（不能保存在当前资源库内）"),
            prompt: TroveL10n.t("maint.s2.snapshot.create", fallback: "创建快照"),
            defaultName: "\(safeLib)_snapshot_\(TroveViewFormatters.compactTimestamp()).sqlite"
        ) else { return }

        libraryOps.startCreateSnapshot(destinationURL: dst, appState: appState)
    }

    private func chooseAndRestoreExternalSnapshot() {
        guard let src = TroveFilePanel.chooseFile(
            message: TroveL10n.t("maint.s2.panel.restore_snapshot.msg", fallback: "选择要恢复的 SQLite 快照文件（.sqlite / .db）"),
            prompt: TroveL10n.t("maint.s2.panel.restore_snapshot.prompt", fallback: "选择快照")
        ) else { return }
        pendingRestoreSnapshotName = src.lastPathComponent
        pendingRestoreSnapshotPath = src.path
    }

    private func chooseAndRelinkSingleItem(_ item: MissingItemEntry) {
        guard let fileURL = TroveFilePanel.chooseFile(
            message: TroveL10n.f("maint.s2.panel.relink_single.msg", fallback: "为缺失条目「%@」选择新的原始文件", item.name),
            prompt: TroveL10n.t("maint.s2.panel.relink_single.prompt", fallback: "重定位文件")
        ) else { return }

        libraryOps.startRelinkSingleItem(item: item, newFileURL: fileURL, appState: appState)
    }

    private func chooseAndAutoRelinkDirectory() {
        guard let dirURL = TroveFilePanel.chooseDirectory(
            message: TroveL10n.t("delivery.maint.scanHelp", fallback: "按名称、格式、大小和原目录查找候选。确认前不会更改任何文件关联。"),
            prompt: TroveL10n.t("delivery.maint.scan", fallback: "扫描目录"),
            canCreateDirectories: false
        ) else { return }

        relinkRoot = dirURL
    }

    private func performEmptyTrash() {
        libraryOps.startEmptyTrash(appState: appState)
    }
}
