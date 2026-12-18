import AppKit
import Foundation
import SwiftUI

private struct TroveSettingsAppIconPickerRow: View {
    @Binding var selection: AppIconStyle
    var animationsEnabled: Bool = true

    private static let tileColumns: [GridItem] = [
        GridItem(.adaptive(minimum: 72, maximum: 92), spacing: 8)
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                SettingsRowLabel(
                    TroveL10n.t("settings.app_icon.title", fallback: "应用图标"),
                    subtitle: selection.detailDescription
                )
                Spacer(minLength: 8)
                Text(selection.label)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            LazyVGrid(columns: Self.tileColumns, alignment: .leading, spacing: 8) {
                ForEach(AppIconStyle.allCases) { style in
                    TroveAppIconOptionTile(
                        style: style,
                        isSelected: selection == style,
                        animationsEnabled: animationsEnabled
                    ) {
                        if selection != style { selection = style }
                    }
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(TroveL10n.t("settings.app_icon.a11y", fallback: "应用图标配色"))
        }
        .padding(.vertical, 4)
    }
}

private struct TroveAppIconOptionTile: View {
    let style: AppIconStyle
    let isSelected: Bool
    var animationsEnabled: Bool = true
    let action: () -> Void

    @ViewState private var isHovered: Bool = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: TroveGlassTokens.cardRadius, style: .continuous)

        Button(action: action) {
            VStack(spacing: 6) {
                ZStack(alignment: .bottomTrailing) {
                    Image(nsImage: TroveAppIconRenderer.previewImage(for: style, pixelSize: 128))
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 48, height: 48)
                        .shadow(color: TroveGlassTokens.panelShadow, radius: 3, x: 0, y: 1.5)

                    if isSelected {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 13, weight: .semibold))
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(Color(nsColor: .controlBackgroundColor), Color.accentColor)
                            .offset(x: 2, y: 2)
                    }
                }
                .frame(width: 48, height: 48)

                Text(style.shortLabel)
                    .font(.caption)
                    .fontWeight(isSelected ? .semibold : .regular)
                    .foregroundStyle(isSelected ? Color.primary : Color.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 4)
            .padding(.vertical, 8)
            .background(
                isSelected
                    ? Color.accentColor.opacity(isHovered ? 0.16 : 0.11)
                    : (isHovered ? TroveGlassTokens.controlSurfaceHoverFill : Color.clear),
                in: shape
            )
            .overlay(
                shape
                    .strokeBorder(
                        isSelected ? Color.accentColor.opacity(0.55) : TroveGlassTokens.specularBorder,
                        lineWidth: isSelected ? 1.5 : 0.5
                    )
                    .allowsHitTesting(false)
            )
            .contentShape(shape)
        }
        .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
        .onHover { isHovered = $0 }
        .troveMotion(TroveMotion.hover, value: isHovered, enabled: animationsEnabled)
        .help(style.detailDescription)
        .accessibilityLabel(style.label)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

// MARK: - Pane 1: General (`SettingsTab.general`)

struct GeneralSettingsPane: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var cloudSync: CloudSyncStore
    @ObservedObject private var loginManager = TroveLaunchAtLoginManager.shared
    @ObservedObject private var updateChecker = TroveUpdateChecker.shared
    @ObservedObject private var spotlight = CoreSpotlightIndexer.shared
    @ObservedObject private var externalEditWatcher = ExternalEditWatcher.shared
    @ObservedObject private var cliInstaller = TroveCLIInstaller.shared
    @Environment(\.settingsSearchQuery) private var settingsSearchQuery
    @ViewState private var isSyncingXmp: Bool = false
    @ViewState private var lastXmpSyncSummary: String? = nil

    private static let searchSections: [(id: String, keywords: String)] = [
        ("appearance", "外观 appearance 图标 icon logo 徽标 碧玺 翠绿 祖母绿 翡翠 琉璃 靛蓝 曜石 emerald tourmaline 深色 浅色 dark light 语言 language 中文 english"),
        ("behavior", "应用行为 behavior 原位 inplace 隐藏 hide 删除 delete 废纸篓 trash 确认 confirm 弹窗 菜单栏 menubar 常驻 登录 login 启动 更新 update"),
        ("privacy", "隐私 privacy 遮罩 shield 老板键 boss 私密 vault 自动锁定 autolock"),
        ("system", "系统集成 system spotlight 聚焦 外部编辑 external edit 版本 cli 命令行 trove"),
        ("library", "资源库 library 存储模式 路径 path 位置 location 新建 迁移 migrate 直连 挂载 mount 冲突 conflict"),
        ("photos", "apple photos 照片 色彩 palette 回填"),
        ("xmp", "原位 inplace xmp sidecar 元数据 落盘 inbox 目录"),
        ("diagnostics", "诊断 diagnostics 应用支持目录 app support 欢迎 onboarding 引导"),
    ]

    init(appState: AppState) {
        self.appState = appState
        self._cloudSync = ObservedObject(wrappedValue: appState.cloudSync)
    }

    private var hasAnyConflict: Bool {
        appState.hasSyncConflict || !cloudSync.cloudConflictVersions.isEmpty
    }

    var body: some View {
        ScrollViewReader { proxy in
            Form {
                appearanceLanguageSection
                    .id("appearance")
                appBehaviorSection
                    .id("behavior")
                privacySection
                    .id("privacy")
                systemIntegrationSection
                    .id("system")
                librarySection
                    .id("library")
                if appState.libHandle != nil && appState.isApplePhotosLibrary {
                    applePhotosPaletteSection
                        .id("photos")
                }
                if appState.libHandle != nil && appState.libraryKind == .inPlaceFolder && !appState.isApplePhotosLibrary {
                    inPlaceXmpSection
                        .id("xmp")
                }
                diagnosticsSection
                    .id("diagnostics")
            }
            .formStyle(.grouped)
            .troveSettingsFormBottomInset(24)
            .onAppear {
                loginManager.refreshStatus()
                cliInstaller.refreshStatus()
                if let target = SettingsSearchMatcher.firstMatchingSectionId(query: settingsSearchQuery, sections: Self.searchSections) {
                    proxy.scrollTo(target, anchor: .top)
                }
            }
            .troveOnChange(of: settingsSearchQuery) { _, next in
                if let target = SettingsSearchMatcher.firstMatchingSectionId(query: next, sections: Self.searchSections) {
                    troveWithAnimation(.easeOut(duration: 0.18)) {
                        proxy.scrollTo(target, anchor: .top)
                    }
                }
            }
        }
    }

    private var appearanceLanguageSection: some View {
        Section(TroveL10n.t("settings.general.appearance_language", fallback: "外观与语言")) {
            Picker(TroveL10n.t("settings.general.appearance", fallback: "应用外观"), selection: $appState.appearanceMode) {
                ForEach(AppearanceMode.allCases) { mode in
                    Text(mode.label).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .troveSettingsSearchHighlight(matching: "外观 appearance 深色 浅色 dark light \(TroveL10n.t("settings.general.appearance", fallback: "应用外观"))")

            TroveSettingsAppIconPickerRow(
                selection: $appState.appIconStyle,
                animationsEnabled: appState.displayOptions.enableAnimations
            )

            Picker(TroveL10n.t("settings.language", fallback: "界面语言"), selection: $appState.languagePreference) {
                ForEach(TroveLanguagePreference.allCases) { pref in
                    Text(pref.label).tag(pref)
                }
            }
            .pickerStyle(.segmented)
            .troveSettingsSearchHighlight(matching: "语言 language 中文 english \(TroveL10n.t("settings.language", fallback: "界面语言"))")
        }
    }

    private var appBehaviorSection: some View {
        Section(TroveL10n.t("settings.general.behavior", fallback: "应用行为")) {
            Toggle(isOn: Binding(
                get: { !appState.skipInPlaceHideConfirm },
                set: { appState.setSkipInPlaceHideConfirm(!$0) }
            )) {
                SettingsRowLabel(
                    TroveL10n.t("settings.inplace_hide_confirm.title", fallback: "原位移除时显示确认提示"),
                    subtitle: TroveL10n.t(
                        "settings.inplace_hide_confirm.subtitle",
                        fallback: "关闭后，按 ⌘⌫ 将直接仅从 Trove 索引隐藏原位素材（不动磁盘文件，可用 ⌘Z 撤销）；仍可通过右键菜单「移至 macOS 系统废纸篓…」删除原文件"
                    )
                )
            }

            Toggle(isOn: Binding(
                get: { WorkspaceWindowManager.shared.keepMenuBarResident },
                set: { WorkspaceWindowManager.shared.setKeepMenuBarResident($0) }
            )) {
                SettingsRowLabel(
                    TroveL10n.t("settings.menubar_resident", fallback: "关闭主窗时最小化至菜单栏常驻"),
                    subtitle: TroveL10n.t("settings.menubar_resident.subtitle", fallback: "关闭主窗口后继续在后台保持浏览器扩展采集与监控目录运行")
                )
            }

            Toggle(isOn: Binding(
                get: { loginManager.isEnabled },
                set: { _ = loginManager.setEnabled($0) }
            )) {
                SettingsRowLabel(
                    TroveL10n.t("settings.login.title", fallback: "登录时自动启动"),
                    subtitle: loginManager.statusDescription
                )
            }
            .disabled(!loginManager.isBundleSupported)

            if loginManager.requiresApproval || loginManager.lastErrorMessage != nil {
                SettingsGroupedNotice(
                    icon: loginManager.requiresApproval ? "person.badge.key.fill" : "exclamationmark.triangle.fill",
                    tint: .orange,
                    message: loginManager.lastErrorMessage ?? loginManager.statusDescription
                ) {
                    Button(TroveL10n.t("login.action.open_settings", fallback: "打开系统登录项")) {
                        loginManager.openLoginItemsSettings()
                    }
                    .controlSize(.small)
                }
            }

            if TroveUpdateChecker.isUpdateFeedConfigured {
                Toggle(isOn: $updateChecker.autoCheckEnabled) {
                    SettingsRowLabel(
                        TroveL10n.t("settings.update.auto_check_title", fallback: "自动静默检查更新"),
                        subtitle: TroveL10n.t("settings.update.auto_check_subtitle", fallback: "仅在检测到通过签名校验的新版本时提醒")
                    )
                }

                if updateChecker.autoCheckEnabled {
                    Picker(TroveL10n.t("settings.update.interval_title", fallback: "检查频率"), selection: $updateChecker.checkIntervalHours) {
                        ForEach(TroveUpdateChecker.checkIntervalHourOptions, id: \.self) { hours in
                            Text(TroveUpdateChecker.checkIntervalLabel(for: hours)).tag(hours)
                        }
                    }
                }

                LabeledContent {
                    HStack(spacing: 8) {
                        if updateChecker.isBusy {
                            ProgressView().controlSize(.small)
                        }
                        Button(
                            updateChecker.isChecking
                                ? TroveL10n.t("update.action.checking", fallback: "检查中…")
                                : TroveL10n.t("update.action.check_now", fallback: "立即检查更新")
                        ) {
                            Task { @MainActor in
                                await updateChecker.checkForUpdates(presentAlertIfInteractive: false)
                            }
                        }
                        .disabled(updateChecker.isBusy)
                    }
                } label: {
                    SettingsRowLabel(
                        TroveL10n.t("settings.update.row_title", fallback: "软件更新"),
                        subtitle: updateChecker.statusSummaryText
                    )
                }

                updateStateNoticeRow
            }
        }
    }

    @ViewBuilder
    private var updateStateNoticeRow: some View {
        switch updateChecker.state {
        case .updateAvailable(let rel):
            SettingsGroupedNotice(
                icon: "arrow.down.circle.fill",
                tint: .accentColor,
                message: TroveL10n.f("update.notice.available", fallback: "Trove v%@ 现已发布（当前 v%@）", rel.version, updateChecker.currentVersion)
            ) {
                HStack(spacing: 6) {
                    Button(TroveL10n.t("update.action.release_notes", fallback: "更新日志")) {
                        updateChecker.openReleaseNotes()
                    }
                    .controlSize(.small)
                    if updateChecker.canInstallInApp {
                        Button(TroveL10n.t("update.action.download_and_verify", fallback: "下载并校验")) {
                            updateChecker.downloadAndVerifyUpdate(rel)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    } else {
                        Button(TroveL10n.t("update.action.download", fallback: "打开下载页")) {
                            updateChecker.openDownloadPage()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                }
            }
        case .downloading(_, let progress, _, _):
            HStack(spacing: 8) {
                ProgressView(value: progress).progressViewStyle(.linear)
                Text("\(Int((progress * 100.0).rounded()))%")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Button(TroveL10n.t("common.cancel", fallback: "取消")) {
                    updateChecker.cancelDownload()
                }
                .controlSize(.small)
            }
        case .verifying(_, let stage):
            SettingsGroupedNotice(
                icon: "checkmark.shield",
                tint: .accentColor,
                message: TroveL10n.f("update.notice.verifying", fallback: "正在执行安全校验：%@…", stage)
            )
        case .readyToInstall(let rel, _, _):
            SettingsGroupedNotice(
                icon: "checkmark.seal.fill",
                tint: .green,
                message: TroveL10n.f("update.notice.ready_install", fallback: "Trove v%@ 已通过校验，可安装并重启", rel.version)
            ) {
                HStack(spacing: 6) {
                    Button(TroveL10n.t("action.reveal_finder", fallback: "在 Finder 中显示")) {
                        updateChecker.revealStagedUpdateInFinder()
                    }
                    .controlSize(.small)
                    Button(TroveL10n.t("update.action.install_relaunch", fallback: "安装并重启")) {
                        updateChecker.installStagedUpdateAndRelaunch()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
            }
        case .failed(let errMsg):
            SettingsGroupedNotice(
                icon: "exclamationmark.triangle.fill",
                tint: .orange,
                message: TroveL10n.f("update.status.failed", fallback: "检查失败：%@", errMsg)
            ) {
                Button(TroveL10n.t("common.retry", fallback: "重试")) {
                    Task { @MainActor in
                        await updateChecker.checkForUpdates(presentAlertIfInteractive: false)
                    }
                }
                .controlSize(.small)
                .disabled(updateChecker.isBusy)
            }
        case .idle, .checking, .upToDate, .installing:
            EmptyView()
        }
    }

    private var privacySection: some View {
        Section {
            LabeledContent {
                Button(
                    appState.privacyVault.isPrivacyShieldActive
                        ? TroveL10n.t("settings.privacy.boss_key_deactivate", fallback: "退出遮罩")
                        : TroveL10n.t("settings.privacy.boss_key_activate", fallback: "立即开启")
                ) {
                    appState.privacyVault.togglePrivacyShield()
                }
            } label: {
                SettingsRowLabel(
                    TroveL10n.t("settings.privacy.boss_key_title", fallback: "一键隐私遮罩 (⌘⇧H)"),
                    subtitle: TroveL10n.t("settings.privacy.boss_key_subtitle", fallback: "按下 ⌘⇧H 立即模糊整窗并静音音视频播放，再次按下恢复")
                )
            }

            Picker(
                TroveL10n.t("settings.privacy.autolock_title", fallback: "私密空间自动锁定"),
                selection: Binding(
                    get: { appState.privacyVault.autoLockMinutes },
                    set: { appState.privacyVault.autoLockMinutes = $0 }
                )
            ) {
                ForEach(PrivacyVaultController.autoLockMinuteOptions, id: \.self) { mins in
                    Text(PrivacyVaultController.autoLockLabel(for: mins)).tag(mins)
                }
            }
            .troveSettingsSearchHighlight(matching: "私密 vault 自动锁定 autolock privacy \(TroveL10n.t("settings.privacy.autolock_title", fallback: "私密空间自动锁定"))")

            let vaultKey = appState.currentVaultLibraryKey
            if appState.privacyVault.hasVaultFolders(forLibraryKey: vaultKey) {
                let isUnlocked = appState.privacyVault.isVaultUnlocked(forLibraryKey: vaultKey)
                LabeledContent {
                    Button(
                        isUnlocked
                            ? TroveL10n.t("privacy.vault.toolbar.lock", fallback: "锁定私密空间")
                            : TroveL10n.t("privacy.vault.toolbar.unlock", fallback: "解锁私密空间")
                    ) {
                        if isUnlocked {
                            appState.privacyVault.lockVault(libraryKey: vaultKey)
                        } else {
                            Task { @MainActor in
                                let (ok, errMsg) = await appState.privacyVault.authenticateAndUnlock(
                                    reason: TroveL10n.t("privacy.vault.auth_reason", fallback: "验证身份以解锁私密保险箱文件夹"),
                                    libraryKey: vaultKey
                                )
                                if ok {
                                    TroveHaptics.perform(.vaultUnlock)
                                } else if let errMsg, !errMsg.isEmpty {
                                    appState.showToast(errMsg, severity: .warning)
                                }
                            }
                        }
                    }
                } label: {
                    SettingsRowLabel(
                        TroveL10n.t("settings.privacy.vault_status_title", fallback: "当前私密空间状态"),
                        subtitle: TroveL10n.f(
                            "settings.privacy.vault_status_detail",
                            fallback: "已保护 %d 个根文件夹（%@）",
                            appState.privacyVault.vaultFolderIds(forLibraryKey: vaultKey).count,
                            isUnlocked
                                ? TroveL10n.t("settings.privacy.state_unlocked", fallback: "已解锁")
                                : TroveL10n.t("settings.privacy.state_locked", fallback: "已锁定")
                        )
                    )
                }
            }
        } header: {
            Text(TroveL10n.t("settings.privacy.title", fallback: "隐私保护"))
        } footer: {
            Text(TroveL10n.t("settings.privacy.footer", fallback: "在侧边栏文件夹右键菜单中可将任意文件夹设为私密空间。锁定时在全库、搜索与外部接口中自动隔离，息屏后自动重锁。"))
        }
    }

    private var systemIntegrationSection: some View {
        let spotlightSubtitle: String = {
            if !CoreSpotlightIndexer.isSystemIndexingAvailable {
                return TroveL10n.t("spotlight.status.unavailable", fallback: "当前系统环境不支持 Spotlight 索引")
            }
            if spotlight.isIndexing {
                return TroveL10n.t("spotlight.status.indexing", fallback: "正在增量同步 Spotlight 索引…")
            }
            if spotlight.indexedItemCount > 0 || spotlight.excludedPrivateCount > 0 {
                return TroveL10n.f("spotlight.status.synced_fmt", fallback: "已索引 %d 项非私密素材（已隔离 %d 项私密素材）", spotlight.indexedItemCount, spotlight.excludedPrivateCount)
            }
            return TroveL10n.t("settings.spotlight.subtitle", fallback: "将标题、标签、备注与识别文字增量同步至 macOS 聚焦搜索，自动排除私密空间")
        }()

        let cliStatusLabel: (String, AIStatusBadge.Style) = {
            switch cliInstaller.status {
            case .installed: return (TroveL10n.t("cli.badge.installed", fallback: "已安装"), .active)
            case .installedOtherTrove: return (TroveL10n.t("cli.badge.other_trove", fallback: "指向其他 Trove"), .warning)
            case .conflictNonTrove: return (TroveL10n.t("cli.badge.conflict", fallback: "路径冲突"), .warning)
            case .notInstalled: return (TroveL10n.t("cli.badge.not_installed", fallback: "未安装"), .neutral)
            }
        }()

        return Section {
            Toggle(isOn: $spotlight.isEnabled) {
                SettingsRowLabel(
                    TroveL10n.t("settings.spotlight.title", fallback: "macOS Spotlight 增量搜索"),
                    subtitle: spotlightSubtitle
                )
            }
            .disabled(!CoreSpotlightIndexer.isSystemIndexingAvailable)

            HStack(spacing: 8) {
                if spotlight.isIndexing { ProgressView().controlSize(.small) }
                Button(TroveL10n.t("settings.spotlight.rebuild_btn", fallback: "重建 Spotlight 索引")) {
                    spotlight.rebuildIndex(for: appState)
                }
                .disabled(!CoreSpotlightIndexer.isSystemIndexingAvailable || spotlight.isIndexing || appState.libHandle == nil)

                Button(TroveL10n.t("settings.spotlight.clear_btn", fallback: "清除索引")) {
                    spotlight.clearIndex(for: appState)
                }
                .disabled(!CoreSpotlightIndexer.isSystemIndexingAvailable || spotlight.isIndexing)
            }

            Toggle(isOn: $externalEditWatcher.isEnabled) {
                SettingsRowLabel(
                    TroveL10n.t("settings.ext_edit.title", fallback: "外部编辑自动留存版本"),
                    subtitle: externalEditWatcher.lastCapturedSummary
                        ?? TroveL10n.t("settings.ext_edit.subtitle", fallback: "在外部应用保存素材后自动保留历史版本并更新缩略图")
                )
            }

            LabeledContent {
                HStack(spacing: 8) {
                    AIStatusBadge(cliStatusLabel.0, style: cliStatusLabel.1)
                    Picker("", selection: $cliInstaller.selectedLocation) {
                        ForEach(TroveCLIInstallLocation.allCases) { loc in
                            Text(loc.shortLabel).tag(loc)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 200)
                }
            } label: {
                SettingsRowLabel(
                    TroveL10n.t("settings.cli.title", fallback: "trove 命令行工具"),
                    subtitle: TroveL10n.f("settings.cli.subtitle_fmt", fallback: "安装至 %@，支持终端检索与批量导出", cliInstaller.selectedLocation.displayLabel)
                )
            }

            HStack(spacing: 8) {
                Button(
                    cliInstaller.status == .installed(
                        linkPath: cliInstaller.selectedLocation.targetURL.path,
                        targetPath: cliInstaller.bundledCLIPath
                    )
                        ? TroveL10n.t("cli.action.reinstall", fallback: "重新安装 CLI")
                        : TroveL10n.t("cli.action.install", fallback: "安装 CLI")
                ) {
                    _ = cliInstaller.install(appState: appState)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!cliInstaller.isBundledCLIAvailable)

                Button(TroveL10n.t("cli.action.uninstall", fallback: "卸载 CLI"), role: .destructive) {
                    _ = cliInstaller.uninstall(appState: appState)
                }
                .disabled(!cliInstaller.status.isInstalledForTrove)

                Button(
                    cliInstaller.copiedCommandFeedback
                        ? TroveL10n.t("cli.action.copied", fallback: "已复制命令")
                        : TroveL10n.t("cli.action.copy_cmd", fallback: "复制安装命令")
                ) {
                    cliInstaller.copyInstallCommand(appState: appState)
                }
            }

            if let msg = cliInstaller.lastMessage, !msg.isEmpty {
                SettingsGroupedNotice(
                    icon: cliInstaller.lastMessageIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill",
                    tint: cliInstaller.lastMessageIsError ? .orange : .green,
                    message: msg
                )
            } else if cliInstaller.selectedLocation == .userLocalBin && !cliInstaller.isSelectedLocationInPATH {
                SettingsGroupedNotice(
                    icon: "info.circle.fill",
                    tint: .secondary,
                    message: TroveL10n.t("cli.notice.path_hint", fallback: "若终端提示找不到 trove，请将 export PATH=\"$HOME/.local/bin:$PATH\" 加入 ~/.zshrc。")
                )
            }
        } header: {
            Text(TroveL10n.t("settings.system_ops.section", fallback: "系统集成与命令行"))
        } footer: {
            Text(TroveL10n.t("settings.system_ops.footer", fallback: "私密空间资产不会进入 Spotlight 索引，直连文件夹也不会改动源目录结构。"))
        }
    }

    private var librarySection: some View {
        Section {
            LabeledContent(TroveL10n.t("settings.general.current_library", fallback: "当前资源库")) {
                HStack(spacing: 6) {
                    Text(appState.libHandle != nil ? appState.libraryName : TroveL10n.t("settings.general.not_open", fallback: "未打开"))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    if appState.libHandle != nil {
                        LibraryKindBadge(kind: appState.libraryKind, compact: true)
                    }
                }
            }

            if appState.libHandle != nil {
                LabeledContent(TroveL10n.t("settings.general.storage_mode", fallback: "存储模式")) {
                    Text(appState.libraryKind.displayName).foregroundStyle(.secondary)
                }
            }

            if !appState.libraryPath.isEmpty {
                LabeledContent(TroveL10n.t("settings.general.location", fallback: "位置")) {
                    HStack(spacing: 8) {
                        Text(TroveSettingsHelpers.abbreviatedPath(appState.libraryPath))
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(appState.libraryPath)
                        Button(TroveL10n.t("action.reveal_finder", fallback: "在 Finder 中显示")) {
                            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: appState.libraryPath)])
                        }
                        .controlSize(.small)
                    }
                }
            }

            HStack(spacing: 8) {
                Button(TroveL10n.t("settings.general.new_or_migrate", fallback: "新建或迁移…")) {
                    let mode: LibrarySetupWizardMode = (appState.libraryKind == .eagleLegacy && !appState.libraryPath.isEmpty)
                        ? .migrate(preselectedSource: appState.libraryPath)
                        : .create
                    appState.openSetupWizard(mode)
                    TroveSettingsHelpers.bringMainLibraryWindowToFront(for: appState.windowSessionId)
                }
                Button(TroveL10n.t("settings.general.mount_folder", fallback: "直连文件夹…")) {
                    appState.openSetupWizard(.mountInPlace)
                    TroveSettingsHelpers.bringMainLibraryWindowToFront(for: appState.windowSessionId)
                }
                Button(TroveL10n.t("settings.general.open_other_library", fallback: "打开其他资源库…")) {
                    appState.openLibraryPanel()
                }
            }

            if appState.libHandle != nil && hasAnyConflict {
                SettingsGroupedNotice(
                    icon: "exclamationmark.triangle.fill",
                    tint: .red,
                    message: TroveL10n.f("settings.general.conflict_notice", fallback: "检测到 %d 处同步冲突，当前已锁定只读保护。", max(1, appState.syncConflictFiles.count + appState.cloudConflictVersions.count))
                ) {
                    Button(TroveL10n.t("settings.general.resolve_action", fallback: "前往处理")) {
                        appState.selectedSettingsTab = .sync
                    }
                    .controlSize(.small)
                }
            } else if appState.libHandle != nil && appState.libraryKind == .troveManaged && appState.isCloudSyncedPath && !appState.syncSafeMode {
                SettingsGroupedNotice(
                    icon: "icloud.fill",
                    tint: .orange,
                    message: TroveL10n.t("settings.general.cloud_tip_notice", fallback: "当前资源库位于云同步目录，建议前往「iCloud 同步」开启安全模式。")
                ) {
                    Button(TroveL10n.t("settings.general.configure_action", fallback: "前往配置")) {
                        appState.selectedSettingsTab = .sync
                    }
                    .controlSize(.small)
                }
            }
        } header: {
            Text(TroveL10n.t("settings.general.library_section", fallback: "资源库"))
        } footer: {
            Text(TroveL10n.t("settings.general.library_footer", fallback: "启动时自动打开上次使用的资源库。"))
        }
    }

    private var applePhotosPaletteSection: some View {
        let paletteSubtitle: String = {
            if appState.isApplePhotosPaletteBackfilling {
                if !appState.applePhotosPaletteBackfillStatus.isEmpty {
                    return appState.applePhotosPaletteBackfillStatus
                }
                return TroveL10n.t("settings.apple_photos.palette_running", fallback: "正在从本地缩略图提取主色板…")
            }
            if !appState.applePhotosPaletteBackfillStatus.isEmpty {
                return appState.applePhotosPaletteBackfillStatus
            }
            if appState.applePhotosMissingPaletteCount > 0 {
                return TroveL10n.f(
                    "settings.apple_photos.palette_missing_fmt",
                    fallback: "尚有 %d 项待补齐色彩索引（仅使用本地缩略图，不主动下载 iCloud 原图）",
                    appState.applePhotosMissingPaletteCount
                )
            }
            return TroveL10n.t(
                "settings.apple_photos.palette_subtitle",
                fallback: "从本地缩略图提取 OKLab 主色板以启用色彩检索，不主动下载 iCloud 原图"
            )
        }()

        return Section {
            LabeledContent {
                HStack(spacing: 8) {
                    if appState.isApplePhotosPaletteBackfilling {
                        ProgressView().controlSize(.small)
                    }
                    Button(
                        appState.isApplePhotosPaletteBackfilling
                            ? TroveL10n.t("settings.apple_photos.palette_btn_running", fallback: "回填中…")
                            : TroveL10n.t("settings.apple_photos.palette_btn", fallback: "回填色彩索引")
                    ) {
                        appState.triggerApplePhotosPaletteBackfillNow()
                    }
                    .disabled(appState.isApplePhotosPaletteBackfilling)
                }
            } label: {
                SettingsRowLabel(
                    TroveL10n.t("settings.apple_photos.palette_row", fallback: "色彩检索索引"),
                    subtitle: paletteSubtitle
                )
            }
        } header: {
            Text(TroveL10n.t("settings.apple_photos.section", fallback: "Apple 照片色彩索引"))
        } footer: {
            Text(TroveL10n.t("settings.apple_photos.palette_footer", fallback: "仅读取本机已有缩略图，纯云端未缓存照片会在浏览或下载后自动补齐色彩索引。"))
        }
    }

    private var inPlaceXmpSection: some View {
        let xmpDisabled = hasAnyConflict || !appState.isWritable
        return Section {
            Picker(
                TroveL10n.t("settings.general.xmp_row", fallback: "XMP Sidecar 互通"),
                selection: Binding(
                    get: { appState.xmpMode },
                    set: { appState.setXmpMode($0) }
                )
            ) {
                ForEach(XmpSidecarMode.allCases) { mode in
                    Text(mode.label).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .disabled(xmpDisabled)
            .help(xmpDisabled ? appState.readOnlyReasonMessage : appState.xmpMode.shortDescription)
            .troveSettingsSearchHighlight(matching: "xmp sidecar 元数据 \(TroveL10n.t("settings.general.xmp_row", fallback: "XMP Sidecar 互通"))")

            LabeledContent {
                HStack(spacing: 8) {
                    if isSyncingXmp { ProgressView().controlSize(.small) }
                    Button(
                        isSyncingXmp
                            ? TroveL10n.t("settings.general.xmp_syncing", fallback: "同步中…")
                            : TroveL10n.t("settings.general.xmp_sync_btn", fallback: "立即同步 XMP")
                    ) {
                        isSyncingXmp = true
                        Task { @MainActor in
                            defer { isSyncingXmp = false }
                            let dir = (appState.xmpMode == .read) ? "import" : "both"
                            if let res = await appState.syncInPlaceXmpSidecars(direction: dir) {
                                lastXmpSyncSummary = TroveL10n.f(
                                    "settings.general.xmp_sync_result",
                                    fallback: "已扫描 %d 项 · 导入 %d · 导出 %d · 错误 %d",
                                    res.scanned, res.imported, res.exported, res.errors.count
                                )
                            }
                        }
                    }
                    .disabled(xmpDisabled || appState.xmpMode == .off || isSyncingXmp)
                }
            } label: {
                SettingsRowLabel(
                    TroveL10n.t("settings.general.xmp_sync_now", fallback: "立即同步 XMP"),
                    subtitle: lastXmpSyncSummary ?? appState.xmpMode.shortDescription
                )
            }

            if let rememberedDir = appState.rememberedInPlaceIngestDirectoryPath {
                LabeledContent {
                    HStack(spacing: 8) {
                        Text(TroveSettingsHelpers.abbreviatedPath(rememberedDir))
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: 160, alignment: .trailing)
                            .help(rememberedDir)
                        Button(TroveL10n.t("settings.general.reset_ingest_dir", fallback: "重置")) {
                            appState.clearRememberedInPlaceIngestDirectory()
                        }
                        .controlSize(.small)
                    }
                } label: {
                    SettingsRowLabel(
                        TroveL10n.t("settings.general.remembered_ingest_dir", fallback: "记住的默认落盘目录"),
                        subtitle: TroveL10n.t("settings.general.remembered_ingest_dir_subtitle", fallback: "在根目录或虚拟合集粘贴/采集时将直接写入此物理子目录")
                    )
                }
            }
        } header: {
            Text(TroveL10n.t("settings.general.inplace_section", fallback: "原位文件夹与元数据互通"))
        } footer: {
            Text(TroveL10n.t("settings.general.inplace_footer", fallback: "与 Lightroom Classic、Adobe Bridge 互通标准 .xmp 旁车文件。"))
        }
    }

    private var diagnosticsSection: some View {
        Section(TroveL10n.t("settings.general.diagnostics_section", fallback: "诊断与本地数据")) {
            LabeledContent(TroveL10n.t("settings.general.app_support_dir", fallback: "应用支持目录")) {
                HStack(spacing: 8) {
                    Text(TroveSettingsHelpers.abbreviatedPath(TrovePaths.stateRoot().path))
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: 220, alignment: .trailing)
                        .help(TrovePaths.stateRoot().path)
                    Button(TroveL10n.t("settings.general.open_in_finder", fallback: "在 Finder 打开")) {
                        NSWorkspace.shared.activateFileViewerSelecting([TrovePaths.stateRoot()])
                    }
                    .controlSize(.small)
                }
            }

            LabeledContent {
                Button(TroveL10n.t("menu.export_diagnostics", fallback: "导出脱敏诊断包…")) {
                    TroveDiagnostics.shared.presentExportDiagnosticsPanel(appState: appState)
                }
            } label: {
                SettingsRowLabel(
                    TroveL10n.t("settings.general.diagnostics_row", fallback: "故障诊断"),
                    subtitle: TroveL10n.t("settings.general.diagnostics_subtitle_zip", fallback: "导出脱敏 .zip 诊断包，自动剔除隐私路径与令牌")
                )
            }

            LabeledContent {
                Button(TroveL10n.t("settings.general.reopen_onboarding", fallback: "重新打开引导…")) {
                    TroveSettingsHelpers.bringMainLibraryWindowToFront(for: appState.windowSessionId)
                    FirstRunOnboardingController.shared.present()
                }
            } label: {
                SettingsRowLabel(
                    TroveL10n.t("settings.general.onboarding_row", fallback: "欢迎与上手引导"),
                    subtitle: TroveL10n.t("settings.general.onboarding_subtitle", fallback: "随时重温素材库模式、演示库入口与核心快捷键")
                )
            }
        }
    }
}
