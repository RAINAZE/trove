import AppKit
import Foundation
import SwiftUI

// MARK: - Guided 3-Step "Move Library to iCloud Drive / Move to Local Disk" Sheet

struct ICloudMoveLibrarySheet: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var cloudSync: CloudSyncStore
    @ObservedObject private var migrator: ICloudLibraryMigrator
    @Environment(\.dismiss) private var dismiss

    @ViewState private var moveToICloud: Bool = true
    @ViewState private var cloudRoots: [DiscoveredCloudRoot] = []
    @ViewState private var selectedCloudRootId: String = ""
    @ViewState private var destinationParentDir: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Pictures/Trove", isDirectory: true)
    @ViewState private var keepSourceBackup: Bool = true
    @ViewState private var didInitialize: Bool = false
    @ViewState private var finalDestinationPath: String = ""
    @ViewState private var errorText: String? = nil

    init(appState: AppState) {
        self.appState = appState
        self._cloudSync = ObservedObject(wrappedValue: appState.cloudSync)
        self._migrator = ObservedObject(wrappedValue: appState.cloudMigrator)
    }

    private var selectedCloudRoot: DiscoveredCloudRoot? {
        cloudRoots.first(where: { $0.id == selectedCloudRootId }) ?? cloudRoots.first
    }

    private var targetCloudIsICloud: Bool {
        selectedCloudRoot == nil || selectedCloudRoot?.kind == .iCloudDrive
    }

    private var targetCloudName: String {
        selectedCloudRoot?.name ?? "iCloud Drive"
    }

    private var hasThirdPartyCloudRoots: Bool {
        cloudRoots.contains(where: { $0.kind != .iCloudDrive })
    }

    private var isManagedLibrary: Bool {
        appState.libHandle != nil && appState.libraryKind == .troveManaged
    }

    private var hasActiveConflict: Bool {
        appState.hasSyncConflict || !appState.cloudConflictVersions.isEmpty
    }

    private var sourceURL: URL {
        URL(fileURLWithPath: appState.libraryPath, isDirectory: true).standardizedFileURL
    }

    private var targetLibraryURL: URL {
        destinationParentDir
            .appendingPathComponent(sourceURL.lastPathComponent, isDirectory: true)
            .standardizedFileURL
    }

    private var preflightError: String? {
        if appState.libHandle == nil || appState.libraryPath.isEmpty {
            return TroveL10n.t("icloud.move.err.no_library", fallback: "当前未打开资源库")
        }
        if !isManagedLibrary {
            return TroveL10n.t(
                "icloud.move.err.not_managed",
                fallback: "仅 Trove 原生托管库（.trovelib）支持一键迁入/迁出 iCloud Drive；Eagle 库请先无损迁移为 .trovelib，原位文件夹请直接在 Finder 移动目录。"
            )
        }
        if hasActiveConflict {
            return TroveL10n.t(
                "icloud.move.err.has_conflict",
                fallback: "当前资源库存在未解决的云同步冲突，请先完成冲突恢复后再执行迁移。"
            )
        }
        if moveToICloud && cloudRoots.isEmpty && appState.cloudProvider.cloudDriveRootURL == nil {
            return TroveL10n.t(
                "icloud.move.err.no_drive",
                fallback: "未检测到可用的 iCloud Drive 目录，请先在 macOS 系统设置中登录 Apple 账户并开启 iCloud Drive。"
            )
        }
        if sourceURL.path == targetLibraryURL.path {
            return TroveL10n.t("icloud.move.err.same_path", fallback: "目标位置与当前资源库位置相同，请选择其他目录。")
        }
        if targetLibraryURL.path.hasPrefix(sourceURL.path + "/") || sourceURL.path.hasPrefix(targetLibraryURL.path + "/") {
            return TroveL10n.t("icloud.move.err.nested_path", fallback: "目标目录不能位于源资源库内部或祖先目录。")
        }
        if FileManager.default.fileExists(atPath: targetLibraryURL.path) {
            return TroveL10n.f(
                "icloud.move.err.exists",
                fallback: "目标位置已存在同名资源库「%@」，请更换目标目录。",
                targetLibraryURL.lastPathComponent
            )
        }
        return nil
    }

    private var isRunning: Bool {
        migrator.phase.isActive
    }

    private var isCompleted: Bool {
        if case .completed = migrator.phase { return true }
        return false
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if isRunning {
                        runningCard
                    } else if case .completed(let dstPath) = migrator.phase {
                        completedCard(destinationPath: dstPath)
                    } else {
                        configurationContent
                    }
                }
                .padding(20)
            }
            .troveSoftTopScrollEdge()

            Divider()
            footerBar
        }
        .frame(width: 600, height: 490)
        .onAppear {
            initializeIfNeeded()
        }
        .onDisappear {
            switch migrator.phase {
            case .failed, .cancelled:
                migrator.phase = .idle
                migrator.progress = 0
                migrator.detailText = ""
            default:
                break
            }
        }
    }

    // MARK: - Header & Footer

    private var headerBar: some View {
        HStack(spacing: 12) {
            Image(systemName: moveToICloud ? "icloud.and.arrow.up.fill" : "internaldrive.fill")
                .font(.title2)
                .foregroundStyle(Color.accentColor)
                .symbolRenderingMode(.hierarchical)

            VStack(alignment: .leading, spacing: 2) {
                Text(
                    moveToICloud
                        ? (targetCloudIsICloud
                            ? TroveL10n.t("icloud.move.header.to_icloud", fallback: "将资源库安全迁移至 iCloud Drive")
                            : TroveL10n.f("icloud.move.header.to_cloud", fallback: "将资源库安全迁移至 %@", targetCloudName))
                        : TroveL10n.t("icloud.move.header.to_local", fallback: "将资源库迁回本地磁盘")
                )
                    .font(.headline)
                Text(TroveL10n.t("icloud.move.header.subtitle", fallback: "安全复制并校验完整性 · 自动衔接本地缩略图与 AI 索引，无需重建"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.body)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help(
                isRunning
                    ? TroveL10n.t("wizard.header.close_bg_help", fallback: "关闭向导（任务将在后台继续运行）")
                    : TroveL10n.t("common.close", fallback: "关闭")
            )
            .accessibilityLabel(TroveL10n.t("icloud.move.a11y.close", fallback: "关闭资源库迁移窗口"))
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    private var footerBar: some View {
        HStack(spacing: 10) {
            if isRunning {
                Text(TroveL10n.t("icloud.move.footer.running", fallback: "可随时关闭窗口，迁移将在后台安全继续"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                Spacer()
                Button(TroveL10n.t("icloud.move.action.cancel_migration", fallback: "取消迁移")) {
                    migrator.cancel()
                }
                .buttonStyle(.bordered)
                Button(TroveL10n.t("action.run_in_background", fallback: "后台继续")) {
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.cancelAction)
            } else if case .completed(let dstPath) = migrator.phase {
                Button(TroveL10n.t("action.reveal_finder", fallback: "在 Finder 中显示")) {
                    let p = dstPath.isEmpty ? finalDestinationPath : dstPath
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: p)])
                }
                .buttonStyle(.bordered)
                Spacer()
                Button(TroveL10n.t("common.done", fallback: "完成")) {
                    migrator.phase = .idle
                    migrator.progress = 0
                    migrator.detailText = ""
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            } else {
                Text(TroveL10n.t("icloud.move.footer.idle", fallback: "迁移前自动保存未提交更改，原库全程只读保护"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button(TroveL10n.t("common.cancel", fallback: "取消")) {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button(
                    moveToICloud
                        ? (targetCloudIsICloud
                            ? TroveL10n.t("icloud.move.cta.to_icloud", fallback: "开始迁移至 iCloud Drive")
                            : TroveL10n.f("icloud.move.cta.to_cloud", fallback: "开始迁移至 %@", targetCloudName))
                        : TroveL10n.t("icloud.move.cta.to_local", fallback: "开始迁回本地")
                ) {
                    startMigration()
                }
                .buttonStyle(.borderedProminent)
                .disabled(preflightError != nil)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    // MARK: - Step 1: Configuration & Preflight

    @ViewBuilder
    private var configurationContent: some View {
        Picker(TroveL10n.t("icloud.move.direction", fallback: "迁移方向"), selection: $moveToICloud) {
            Label(
                hasThirdPartyCloudRoots
                    ? TroveL10n.t("icloud.move.dir.to_cloud", fallback: "移至云盘")
                    : TroveL10n.t("icloud.move.dir.to_icloud", fallback: "移至 iCloud Drive"),
                systemImage: "icloud.and.arrow.up"
            ).tag(true)
            Label(TroveL10n.t("icloud.move.dir.to_local", fallback: "移回本地磁盘"), systemImage: "internaldrive").tag(false)
        }
        .pickerStyle(.segmented)
        .troveOnChange(of: moveToICloud) { _, nextIsCloud in
            applyDefaultDestination(forICloud: nextIsCloud)
            errorText = nil
        }

        AISurfaceCard(padded: false) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 12) {
                    Text(TroveL10n.t("icloud.settings.row.current_library", fallback: "当前资源库"))
                        .font(.callout.weight(.medium))
                        .frame(minWidth: 82, alignment: .leading)
                        .fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(appState.libraryName)
                                .font(.callout.weight(.semibold))
                                .lineLimit(1)
                            LibraryKindBadge(kind: appState.libraryKind, compact: true)
                            if appState.isICloudLibrary {
                                AIStatusBadge(TroveL10n.t("icloud.move.badge.in_icloud", fallback: "已在 iCloud"), style: .accent)
                            } else if appState.isFileProviderCloudLibrary {
                                AIStatusBadge(appState.cloudProviderName, style: .accent)
                            }
                        }
                        Text(TroveL10n.f(
                            "icloud.move.item_stats_fmt",
                            fallback: "%@ 项有效素材 · %@",
                            TroveFormat.count(appState.aliveCount),
                            TroveFormat.bytesU64(appState.aliveBytes)
                        ))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)

                if moveToICloud && !cloudRoots.isEmpty {
                    AISurfaceDivider()

                    HStack(spacing: 12) {
                        Text(TroveL10n.t("icloud.move.row.target_cloud", fallback: "目标云盘"))
                            .font(.callout.weight(.medium))
                            .frame(minWidth: 82, alignment: .leading)
                            .fixedSize(horizontal: true, vertical: false)
                        Picker("", selection: $selectedCloudRootId) {
                            ForEach(cloudRoots) { root in
                                Label(root.name, systemImage: root.kind.sfSymbol).tag(root.id)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .troveOnChange(of: selectedCloudRootId) { _, _ in
                            if moveToICloud {
                                applyDefaultDestination(forICloud: true)
                                errorText = nil
                            }
                        }
                        Spacer()
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                }

                AISurfaceDivider()

                HStack(spacing: 12) {
                    Text(TroveL10n.t("icloud.move.row.dest_parent", fallback: "目标父目录"))
                        .font(.callout.weight(.medium))
                        .frame(minWidth: 82, alignment: .leading)
                        .fixedSize(horizontal: true, vertical: false)
                    Text(Self.abbreviatedPath(destinationParentDir.path))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 6)
                    Button(TroveL10n.t("icloud.move.action.choose_dir", fallback: "选择目录…")) {
                        if let picked = Self.chooseDirectoryPanel(initial: destinationParentDir) {
                            destinationParentDir = picked
                            errorText = nil
                        }
                    }
                    .controlSize(.small)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)

                AISurfaceDivider()

                HStack(alignment: .top, spacing: 12) {
                    Text(TroveL10n.t("icloud.move.row.final_path", fallback: "迁移后路径"))
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 82, alignment: .leading)
                        .fixedSize(horizontal: true, vertical: false)
                    Text(targetLibraryURL.path)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
        }

        if let err = preflightError {
            AIWarningBanner(err)
        } else if let errText = errorText, !errText.isEmpty {
            AIWarningBanner(errText)
        } else if case .failed(let msg) = migrator.phase {
            AIWarningBanner(msg)
        }

        AISurfaceCard(padded: false) {
            VStack(alignment: .leading, spacing: 0) {
                Toggle(isOn: $keepSourceBackup) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(TroveL10n.t("icloud.move.keep_backup.title", fallback: "迁移后保留原位置副本作为安全备份"))
                                .font(.callout.weight(.medium))
                            AIStatusBadge(TroveL10n.t("icloud.move.badge.recommended", fallback: "推荐"), style: .active)
                        }
                        Text(TroveL10n.t("icloud.move.keep_backup.sub", fallback: "关闭此项仅会在完整性校验通过后将原库移入 macOS 系统废纸篓，绝不强制删除。"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .toggleStyle(.checkbox)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)

                AISurfaceDivider()

                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "checkmark.shield.fill")
                        .font(.caption)
                        .foregroundStyle(moveToICloud ? Color.accentColor : Color.green)
                        .padding(.top, 2)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(
                            moveToICloud
                                ? TroveL10n.t("icloud.move.safety.to_icloud_title", fallback: "自动启用单文件云同步安全模式与多机保护")
                                : TroveL10n.t("icloud.move.safety.to_local_title", fallback: "本地缩略图与 AI 索引自动保留")
                        )
                            .font(.caption.weight(.semibold))
                        Text(
                            moveToICloud
                                ? TroveL10n.t(
                                    "icloud.move.safety.to_icloud_body",
                                    fallback: "迁移前会自动切换为单文件安全同步模式以防多机冲突；缩略图、AI 索引与审片缓存保留在本机并自动排除云备份。"
                                )
                                : TroveL10n.t(
                                    "icloud.move.safety.to_local_body",
                                    fallback: "迁回本地磁盘后可使用本地高速模式；缩略图、语义检索与审片状态自动衔接，无需重建。"
                                )
                        )
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
        }
    }

    // MARK: - Step 2: Running Progress

    private var runningCard: some View {
        let pct = Int((migrator.progress * 100.0).rounded())
        return AISurfaceCard {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(migrator.phase.label)
                            .font(.callout.weight(.semibold))
                        if !migrator.detailText.isEmpty {
                            Text(migrator.detailText)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                    }
                    Spacer()
                    Text("\(pct)%")
                        .font(.title3.weight(.semibold).monospacedDigit())
                        .foregroundStyle(Color.accentColor)
                }

                ProgressView(value: min(1.0, max(0.0, migrator.progress)))
                    .progressViewStyle(.linear)

                Text(TroveL10n.t("icloud.move.running.note", fallback: "可随时关闭此窗口，迁移将在后台安全继续；取消操作不会影响原资源库。"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Step 3: Completion Card

    private func completedCard(destinationPath: String) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            AISurfaceCard(padded: false) {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 10) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.title2)
                            .foregroundStyle(.green)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(
                                moveToICloud
                                    ? (targetCloudIsICloud
                                        ? TroveL10n.t("icloud.move.done.to_icloud", fallback: "已迁移至 iCloud Drive 并自动切换")
                                        : TroveL10n.f("icloud.move.done.to_cloud", fallback: "已迁移至 %@ 并自动切换", targetCloudName))
                                    : TroveL10n.t("icloud.move.done.to_local", fallback: "已迁回本地磁盘并自动切换")
                            )
                                .font(.callout.weight(.semibold))
                            Text(destinationPath)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                                .truncationMode(.middle)
                                .textSelection(.enabled)
                        }
                        Spacer()
                        AIStatusBadge(TroveL10n.t("icloud.move.badge.verified", fallback: "校验通过"), style: .active)
                    }
                    .padding(14)

                    AISurfaceDivider()

                    HStack(spacing: 12) {
                        Label(
                            appState.syncSafeMode
                                ? TroveL10n.t("icloud.move.done.sync_safe", fallback: "云同步安全模式")
                                : TroveL10n.t("icloud.move.done.local_fast", fallback: "本地高速模式"),
                            systemImage: "checkmark.shield"
                        )
                        Label(
                            TroveL10n.f("icloud.move.done.items_fmt", fallback: "%@ 项素材", TroveFormat.count(appState.aliveCount)),
                            systemImage: "photo.stack"
                        )
                        Label(
                            keepSourceBackup
                                ? TroveL10n.t("icloud.move.done.kept_backup", fallback: "原库已保留备份")
                                : TroveL10n.t("icloud.move.done.trashed_source", fallback: "原库已移至废纸篓"),
                            systemImage: "archivebox"
                        )
                        Spacer()
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                }
            }
        }
    }

    // MARK: - Helpers

    private func initializeIfNeeded() {
        guard !didInitialize else { return }
        didInitialize = true
        switch migrator.phase {
        case .completed(let dst):
            finalDestinationPath = dst
        case .idle, .failed, .cancelled:
            migrator.phase = .idle
            migrator.progress = 0
            migrator.detailText = ""
        default:
            // Reattaching to an active background migration — preserve live phase & progress.
            break
        }
        let discovered = appState.cloudProvider.discoveredCloudRoots().map {
            DiscoveredCloudRoot(kind: $0.kind, name: $0.name, rootURL: $0.rootURL)
        }
        cloudRoots = discovered
        if let first = discovered.first {
            selectedCloudRootId = first.id
        }
        moveToICloud = !appState.isFileProviderCloudLibrary
        applyDefaultDestination(forICloud: moveToICloud)
    }

    private func applyDefaultDestination(forICloud: Bool) {
        if forICloud {
            if let root = selectedCloudRoot {
                if root.kind == .iCloudDrive, let cloudDefault = appState.cloudProvider.defaultTroveCloudFolderURL {
                    destinationParentDir = cloudDefault
                } else {
                    destinationParentDir = root.defaultTroveFolderURL
                }
            } else if let cloudDefault = appState.cloudProvider.defaultTroveCloudFolderURL {
                destinationParentDir = cloudDefault
            } else {
                destinationParentDir = FileManager.default.homeDirectoryForCurrentUser
                    .appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs/Trove", isDirectory: true)
            }
        } else {
            destinationParentDir = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Pictures/Trove", isDirectory: true)
        }
    }

    private func startMigration() {
        guard preflightError == nil else { return }
        errorText = nil
        let targetICloud = moveToICloud
        let dstParent = destinationParentDir
        let keepBackup = keepSourceBackup

        Task { @MainActor in
            let res = await appState.migrateActiveLibrary(
                toICloud: targetICloud,
                destinationDir: dstParent,
                keepSourceBackup: keepBackup
            )
            switch res {
            case .success(let newURL):
                finalDestinationPath = newURL.path
            case .failure(let err):
                errorText = err.localizedDescription
            }
        }
    }

    @MainActor
    private static func chooseDirectoryPanel(initial: URL) -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        var dir = initial.standardizedFileURL
        while dir.path != "/" && !FileManager.default.fileExists(atPath: dir.path) {
            dir = dir.deletingLastPathComponent()
        }
        panel.directoryURL = dir
        panel.message = TroveL10n.t("icloud.move.panel.message", fallback: "选择迁移后 .trovelib 资源库的存放目录")
        panel.prompt = TroveL10n.t("icloud.move.panel.prompt", fallback: "选择目录")
        return panel.runModal() == .OK ? panel.url : nil
    }

    private static func abbreviatedPath(_ path: String) -> String {
        TroveViewFormatters.abbreviatedPath(path)
    }
}
