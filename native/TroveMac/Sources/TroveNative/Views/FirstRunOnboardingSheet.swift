import AppKit
import SwiftUI

// MARK: - First-Run Onboarding Controller

/// Persists first-run onboarding completion and allows re-opening the 3-step welcome guide
/// at any time from Settings or the Help menu.
@MainActor
final class FirstRunOnboardingController: ObservableObject {
    static let shared = FirstRunOnboardingController()

    private static let completedDefaultsKey = "trove.onboarding.completed"

    @Published var isPresented: Bool = false
    @Published private(set) var hasCompleted: Bool

    private var didEvaluateAutoPresent: Bool = false
    private var pendingPostDismissAction: (@MainActor () -> Void)? = nil

    private init() {
        self.hasCompleted = UserDefaults.standard.bool(forKey: Self.completedDefaultsKey)
    }

    /// Deliberately quiet on first launch: never auto-presents a blocking modal sheet 450 ms after
    /// launch over the Day-0 welcome screen. Users can open the 3-step guide on demand from the
    /// welcome screen, Help menu, or Settings.
    func presentOnFirstLaunchIfNeeded(appState: AppState) {
        didEvaluateAutoPresent = true
    }

    func present() {
        guard !PrivacyVaultController.shared.isPrivacyShieldActive else { return }
        pendingPostDismissAction = nil
        isPresented = true
    }

    func markCompletedAndDismiss() {
        hasCompleted = true
        UserDefaults.standard.set(true, forKey: Self.completedDefaultsKey)
        isPresented = false
    }

    /// Schedules a follow-up presentation (such as `LibrarySetupWizardSheet`) to fire only after
    /// the onboarding sheet finishes dismissing, avoiding macOS SwiftUI dual-sheet drop races.
    func dismissAndPerform(_ action: @escaping @MainActor () -> Void) {
        pendingPostDismissAction = action
        markCompletedAndDismiss()
    }

    func consumePendingPostDismissAction() {
        guard let action = pendingPostDismissAction else { return }
        pendingPostDismissAction = nil
        DispatchQueue.main.async {
            action()
        }
    }
}

// MARK: - Liquid Glass 3-Step First-Run Onboarding Sheet

/// Three-zone macOS Liquid Glass onboarding sheet introducing:
/// 1. Three library modes (`.trovelib` / In-Place Zero-Pollution / Eagle `.library`)
/// 2. Core keyboard shortcuts & Private Vault / Boss-Key isolation
/// 3. Browser extension, `trove` CLI one-click setup, and MCP 2.5 AI agent integration
struct FirstRunOnboardingSheet: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var cliInstaller = TroveCLIInstaller.shared
    @ObservedObject private var ingest: IngestManager
    let onDismiss: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    @ViewState private var currentStep: OnboardingStep = .libraryModes

    enum OnboardingStep: Int, CaseIterable, Identifiable {
        case libraryModes = 0
        case shortcutsAndPrivacy = 1
        case ecosystemQuickStart = 2

        var id: Int { rawValue }

        var shortTitle: String {
            switch self {
            case .libraryModes:
                return TroveL10n.t("onboarding.step1.tab", fallback: "素材库方式")
            case .shortcutsAndPrivacy:
                return TroveL10n.t("onboarding.step2.tab", fallback: "审片与隐私")
            case .ecosystemQuickStart:
                return TroveL10n.t("onboarding.step3.tab", fallback: "扩展与协同")
            }
        }

        var sfSymbol: String {
            switch self {
            case .libraryModes: return "shippingbox"
            case .shortcutsAndPrivacy: return "lock.shield"
            case .ecosystemQuickStart: return "puzzlepiece.extension"
            }
        }

        var headline: String {
            switch self {
            case .libraryModes:
                return TroveL10n.t("onboarding.step1.headline", fallback: "按你的习惯安放每一份创作素材")
            case .shortcutsAndPrivacy:
                return TroveL10n.t("onboarding.step2.headline", fallback: "流畅审片，私密空间自动隔离")
            case .ecosystemQuickStart:
                return TroveL10n.t("onboarding.step3.headline", fallback: "连接浏览器、命令行与 AI 助手")
            }
        }

        var subtitle: String {
            switch self {
            case .libraryModes:
                return TroveL10n.t(
                    "onboarding.step1.subtitle",
                    fallback: "直连现有文件夹、新建带版本保护的素材库，或无损迁入 Eagle 资源库，原文件始终安全。"
                )
            case .shortcutsAndPrivacy:
                return TroveL10n.t(
                    "onboarding.step2.subtitle",
                    fallback: "全键盘快速筛选与触控 ID 私密空间，锁定时自动从搜索、Spotlight 与外部助手隐藏。"
                )
            case .ecosystemQuickStart:
                return TroveL10n.t(
                    "onboarding.step3.subtitle",
                    fallback: "按需启用浏览器采集扩展、终端工具或外部 AI 助手，随时可在设置中管理。"
                )
            }
        }
    }

    init(appState: AppState, onDismiss: @escaping () -> Void) {
        self.appState = appState
        let activeIngest = WorkspaceWindowManager.shared.sharedHTTPIngestManager ?? appState.ingestManager
        self._ingest = ObservedObject(wrappedValue: activeIngest)
        self.onDismiss = onDismiss
    }

    private var strokeWidth: CGFloat {
        contrast == .increased ? 1.5 : 0.6
    }

    private var surfaceFill: Color {
        reduceTransparency ? Color(nsColor: .windowBackgroundColor) : TroveGlassTokens.canvasBackground
    }

    private var cardFill: Color {
        reduceTransparency ? Color(nsColor: .controlBackgroundColor) : TroveGlassTokens.recessedWellFill
    }

    private var cardBorder: Color {
        contrast == .increased ? Color.primary.opacity(0.45) : TroveGlassTokens.specularBorder
    }

    var body: some View {
        VStack(spacing: 0) {
            headerSection
            Divider()
            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 16) {
                    stepTitleBlock
                    stepBodyContent
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            footerSection
        }
        .background(surfaceFill)
        .frame(minWidth: 640, idealWidth: 700, maxWidth: 760, minHeight: 490, idealHeight: 550)
        .onAppear {
            cliInstaller.refreshStatus()
        }
        .onExitCommand {
            onDismiss()
        }
    }

    // MARK: - Zone 1: Header & Step Tabs

    private var headerSection: some View {
        HStack(spacing: 12) {
            Image(nsImage: TroveAppIconRenderer.previewImage(for: appState.appIconStyle, pixelSize: 96))
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .frame(width: 32, height: 32)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(TroveL10n.t("onboarding.title", fallback: "欢迎使用 Trove"))
                    .font(.headline)
                    .foregroundStyle(.primary)
                Text(TroveL10n.f("onboarding.step_counter", fallback: "第 %d 步，共 %d 步", currentStep.rawValue + 1, OnboardingStep.allCases.count))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 12)

            HStack(spacing: 4) {
                ForEach(OnboardingStep.allCases) { step in
                    stepTabButton(step)
                }
            }
            .padding(4)
            .background(
                reduceTransparency ? Color(nsColor: .controlBackgroundColor) : TroveGlassTokens.recessedWellFill,
                in: RoundedRectangle(cornerRadius: TroveGlassTokens.controlRadius + 2, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: TroveGlassTokens.controlRadius + 2, style: .continuous)
                    .strokeBorder(cardBorder, lineWidth: strokeWidth)
                    .allowsHitTesting(false)
            )
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    private func stepTabButton(_ step: OnboardingStep) -> some View {
        let isSelected = (currentStep == step)
        let shape = RoundedRectangle(cornerRadius: TroveGlassTokens.controlRadius, style: .continuous)
        return Button {
            selectStep(step)
        } label: {
            Label(step.shortTitle, systemImage: step.sfSymbol)
                .font(.caption.weight(isSelected ? .semibold : .regular))
                .foregroundStyle(isSelected ? Color.primary : Color.secondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(
                    isSelected
                        ? (reduceTransparency ? Color(nsColor: .selectedControlColor).opacity(0.22) : TroveGlassTokens.segmentedActiveFill)
                        : Color.clear,
                    in: shape
                )
                .contentShape(shape)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func selectStep(_ next: OnboardingStep) {
        guard currentStep != next else { return }
        if let anim = TroveMotion.resolve(TroveMotion.selection, enabled: appState.displayOptions.enableAnimations, reduceMotion: reduceMotion) {
            withAnimation(anim) {
                currentStep = next
            }
        } else {
            currentStep = next
        }
    }

    // MARK: - Zone 2: Scrollable Step Content

    private var stepTitleBlock: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(currentStep.headline)
                .font(.title3.weight(.semibold))
                .foregroundStyle(.primary)
            Text(currentStep.subtitle)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private var stepBodyContent: some View {
        switch currentStep {
        case .libraryModes:
            step1LibraryModesContent
        case .shortcutsAndPrivacy:
            step2ShortcutsAndPrivacyContent
        case .ecosystemQuickStart:
            step3EcosystemQuickStartContent
        }
    }

    // Step 1: Four Library Modes & Creator-First Promise (full-card hit targets matching Welcome)
    private var step1LibraryModesContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            LazyVGrid(
                columns: [
                    GridItem(.flexible(), spacing: 10),
                    GridItem(.flexible(), spacing: 10),
                ],
                spacing: 10
            ) {
                onboardingModeCard(
                    symbol: "folder.badge.gearshape",
                    tint: .teal,
                    title: TroveL10n.t("onboarding.mode.inplace.title", fallback: "直连现有文件夹"),
                    badge: TroveL10n.t("onboarding.mode.inplace.badge", fallback: "零改动"),
                    points: [
                        TroveL10n.t("onboarding.mode.inplace.p1", fallback: "不写入隐藏文件，保留原有目录结构"),
                        TroveL10n.t("onboarding.mode.inplace.p3", fallback: "删除默认仅从索引隐藏，可随时还原"),
                    ],
                    action: {
                        FirstRunOnboardingController.shared.dismissAndPerform {
                            appState.openSetupWizard(.mountInPlace)
                        }
                        onDismiss()
                    }
                )

                onboardingModeCard(
                    symbol: "shippingbox.fill",
                    tint: .accentColor,
                    title: TroveL10n.t("onboarding.mode.managed.title", fallback: "带版本保护的素材库"),
                    badge: TroveL10n.t("onboarding.mode.managed.badge", fallback: "推荐"),
                    points: [
                        TroveL10n.t("onboarding.mode.managed.p1", fallback: "单包收纳，支持版本历史与完整撤销"),
                        TroveL10n.t("onboarding.mode.managed.p3", fallback: "原生支持 iCloud Drive 多机同步"),
                    ],
                    action: {
                        FirstRunOnboardingController.shared.dismissAndPerform {
                            appState.openSetupWizard(.create)
                        }
                        onDismiss()
                    }
                )

                onboardingModeCard(
                    symbol: "arrow.triangle.2.circlepath.circle.fill",
                    tint: .orange,
                    title: TroveL10n.t("onboarding.mode.eagle.title", fallback: "从 Eagle 无损迁入"),
                    badge: TroveL10n.t("onboarding.mode.eagle.badge", fallback: "原库不动"),
                    points: [
                        TroveL10n.t("onboarding.mode.eagle.p1", fallback: "保留原有目录、标签与评分，原库保持只读不变"),
                        TroveL10n.t("onboarding.mode.eagle.p2", fallback: "同盘迁移无需额外占盘空间，几秒即可验证"),
                    ],
                    action: {
                        FirstRunOnboardingController.shared.dismissAndPerform {
                            appState.openSetupWizard(.migrate(preselectedSource: nil))
                        }
                        onDismiss()
                    }
                )

                onboardingModeCard(
                    symbol: "photo.on.rectangle.angled",
                    tint: .pink,
                    title: TroveL10n.t("onboarding.mode.apple_photos.title", fallback: "连接 Apple 照片图库"),
                    badge: TroveL10n.t("onboarding.mode.apple_photos.badge", fallback: "只读直连"),
                    points: [
                        TroveL10n.t("onboarding.mode.apple_photos.p1", fallback: "零拷贝直读系统「照片」原库，绝不改动原图"),
                        TroveL10n.t("onboarding.mode.apple_photos.p2", fallback: "支持人物、相簿与本地语义快速检索"),
                    ],
                    action: {
                        FirstRunOnboardingController.shared.dismissAndPerform {
                            appState.openSetupWizard(.mountApplePhotos)
                        }
                        onDismiss()
                    }
                )
            }

            onboardingCalloutBanner(
                icon: "checkmark.shield.fill",
                tint: .teal,
                title: TroveL10n.t("onboarding.zero_pollution.title", fallback: "原文件始终安全"),
                message: TroveL10n.t(
                    "onboarding.zero_pollution.body",
                    fallback: "缩略图缓存、本地搜索索引与模型文件全部存放在应用支持目录，不会污染你的原始素材文件夹。"
                )
            )

            if appState.libHandle == nil {
                HStack(spacing: 12) {
                    Text(TroveL10n.t("onboarding.mode.click_card_hint", fallback: "点按上方任一卡片即可立即开始"))
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Spacer()

                    Button {
                        FirstRunOnboardingController.shared.dismissAndPerform {
                            DemoLibraryGenerator.openBuiltInDemoLibrary(in: appState)
                        }
                        onDismiss()
                    } label: {
                        Label(
                            TroveL10n.t("welcome.action.demo_library", fallback: "先逛逛内置演示库"),
                            systemImage: "sparkles"
                        )
                    }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                    .foregroundStyle(Color.accentColor)
                }
            }
        }
    }

    private func onboardingModeCard(
        symbol: String,
        tint: Color,
        title: String,
        badge: String,
        points: [String],
        action: @escaping () -> Void
    ) -> some View {
        OnboardingModeCardButton(
            symbol: symbol,
            tint: tint,
            title: title,
            badge: badge,
            points: points,
            cardFill: cardFill,
            cardBorder: cardBorder,
            strokeWidth: strokeWidth,
            action: action
        )
    }

    // Step 2: Core Shortcuts & Private Vault
    private var step2ShortcutsAndPrivacyContent: some View {
        let shortcuts: [(keys: String, title: String, detail: String)] = [
            ("⌘K", TroveL10n.t("onboarding.key.quick_jump", fallback: "快速跳转与命令面板"), TroveL10n.t("onboarding.key.quick_jump_desc", fallback: "直达文件夹、标签、智能规则与操作命令")),
            ("⌘1 – ⌘4", TroveL10n.t("onboarding.key.layouts", fallback: "切换画布布局"), TroveL10n.t("onboarding.key.layouts_desc", fallback: "瀑布流、网格、等高对齐与列表")),
            ("Space / ⌥Space", TroveL10n.t("onboarding.key.preview", fallback: "内置灯箱 / 快速查看"), TroveL10n.t("onboarding.key.preview_desc", fallback: "即时展开全屏灯箱或系统 Quick Look")),
            ("⌥⌘I / ⌘J", TroveL10n.t("onboarding.key.inspector", fallback: "检查器 / 显示选项"), TroveL10n.t("onboarding.key.inspector_desc", fallback: "查看元数据、版本链、C2PA 与卡片样式")),
            ("⌘⇧H", TroveL10n.t("onboarding.key.boss_key", fallback: "一键隐身遮罩（老板键）"), TroveL10n.t("onboarding.key.boss_key_desc", fallback: "瞬间模糊全部窗口并静音音视频")),
            ("⌘⇧L", TroveL10n.t("onboarding.key.vault_lock", fallback: "锁定私密空间"), TroveL10n.t("onboarding.key.vault_lock_desc", fallback: "立即重锁，需触控 ID 或系统密码解锁")),
        ]

        return VStack(alignment: .leading, spacing: 14) {
            LazyVGrid(
                columns: [
                    GridItem(.flexible(minimum: 220), spacing: 12),
                    GridItem(.flexible(minimum: 220), spacing: 12),
                ],
                spacing: 10
            ) {
                ForEach(shortcuts, id: \.keys) { item in
                    let shape = RoundedRectangle(cornerRadius: TroveGlassTokens.cardRadius, style: .continuous)
                    HStack(alignment: .top, spacing: 10) {
                        Text(item.keys)
                            .font(.caption.monospaced().weight(.semibold))
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(
                                reduceTransparency ? Color(nsColor: .windowBackgroundColor) : TroveGlassTokens.controlSurfaceFill,
                                in: RoundedRectangle(cornerRadius: TroveGlassTokens.chipRadius, style: .continuous)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: TroveGlassTokens.chipRadius, style: .continuous)
                                    .strokeBorder(cardBorder, lineWidth: strokeWidth)
                                    .allowsHitTesting(false)
                            )
                            .fixedSize()

                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.title)
                                .font(.callout.weight(.medium))
                                .foregroundStyle(.primary)
                            Text(item.detail)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(cardFill, in: shape)
                    .overlay(
                        shape
                            .strokeBorder(cardBorder, lineWidth: strokeWidth)
                            .allowsHitTesting(false)
                    )
                }
            }

            onboardingCalloutBanner(
                icon: "touchid",
                tint: .purple,
                title: TroveL10n.t("onboarding.vault.title", fallback: "私密空间 · 全链路 0 字节隔离"),
                message: TroveL10n.t(
                    "onboarding.vault.body",
                    fallback: "在侧边栏右键任意文件夹即可设为私密空间。私密文件夹及其全部子目录永不进入 macOS Spotlight 索引、AI 扫描或 MCP Agent 查询，息屏与切换用户也会自动重锁。"
                )
            )
        }
    }

    // Step 3: Browser Extension, CLI & MCP Quick Entry
    private var step3EcosystemQuickStartContent: some View {
        let shape = RoundedRectangle(cornerRadius: TroveGlassTokens.cardRadius, style: .continuous)
        let hasExtDir = IngestManager.hasBundledOrLocalExtension()

        return VStack(alignment: .leading, spacing: 12) {
            VStack(spacing: 0) {
                // Row 1: Browser Extension
                onboardingActionRow(
                    symbol: "puzzlepiece.extension.fill",
                    tint: .teal,
                    title: TroveL10n.t("onboarding.eco.ext.title", fallback: "浏览器采集扩展（Chrome / Arc / Edge）"),
                    subtitle: ingest.serverState.isRunning
                        ? TroveL10n.t("onboarding.eco.ext.running_plain", fallback: "本地采集服务已就绪，支持网页原图、长截图与视频截帧")
                        : TroveL10n.t("onboarding.eco.ext.ready", fallback: "在「采集与监控」设置页生成 6 位配对 PIN 码即可连接浏览器扩展")
                ) {
                    HStack(spacing: 8) {
                        if hasExtDir {
                            Button(TroveL10n.t("onboarding.eco.ext.reveal", fallback: "打开扩展目录")) {
                                ingest.revealExtensionDirectory()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                        Button(TroveL10n.t("onboarding.eco.ext.settings", fallback: "采集设置…")) {
                            FirstRunOnboardingController.shared.dismissAndPerform {
                                appState.openSettings(tab: .ingest)
                            }
                            onDismiss()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }

                Divider().padding(.horizontal, 12)

                // Row 2: Built-in `trove` CLI
                onboardingActionRow(
                    symbol: "terminal.fill",
                    tint: .accentColor,
                    title: TroveL10n.t("onboarding.eco.cli.title", fallback: "内置 trove 命令行工具"),
                    subtitle: cliInstaller.status.isInstalledForTrove
                        ? TroveL10n.f("onboarding.eco.cli.installed", fallback: "已安装至 %@，可在终端直接检索、统计与导出素材", cliInstaller.selectedLocation.displayLabel)
                        : TroveL10n.t("onboarding.eco.cli.not_installed", fallback: "一键安装内置命令行工具，便于在终端或自动化脚本中检索素材")
                ) {
                    HStack(spacing: 8) {
                        if cliInstaller.isBundledCLIAvailable && !cliInstaller.status.isInstalledForTrove {
                            Button(TroveL10n.t("onboarding.eco.cli.install_btn", fallback: "安装 CLI")) {
                                _ = cliInstaller.install(appState: appState)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        } else {
                            Button(
                                cliInstaller.copiedCommandFeedback
                                    ? TroveL10n.t("cli.action.copied", fallback: "已复制命令")
                                    : TroveL10n.t("cli.action.copy_cmd", fallback: "复制安装命令")
                            ) {
                                cliInstaller.copyInstallCommand(appState: appState)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                }

                Divider().padding(.horizontal, 12)

                // Row 3: MCP AI Agent Integration
                onboardingActionRow(
                    symbol: "cpu",
                    tint: .orange,
                    title: TroveL10n.t("onboarding.eco.mcp.title", fallback: "外部 AI 助手接入 (MCP)"),
                    subtitle: TroveL10n.t(
                        "onboarding.eco.mcp.sub",
                        fallback: "默认仅提交待审提案，经你批准后才写入；支持一键配置 Claude、Cursor、VS Code 与 Codex"
                    )
                ) {
                    Button(TroveL10n.t("onboarding.eco.mcp.open_btn", fallback: "配置 MCP…")) {
                        FirstRunOnboardingController.shared.dismissAndPerform {
                            appState.openSettings(tab: .mcp)
                        }
                        onDismiss()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
            .background(cardFill, in: shape)
            .overlay(
                shape
                    .strokeBorder(cardBorder, lineWidth: strokeWidth)
                    .allowsHitTesting(false)
            )

            onboardingCalloutBanner(
                icon: "magnifyingglass.circle.fill",
                tint: .blue,
                title: TroveL10n.t("onboarding.eco.system.title", fallback: "macOS 系统深度集成"),
                message: TroveL10n.t(
                    "onboarding.eco.system.body",
                    fallback: "支持在系统 Spotlight 直接搜图定位、在 Finder / 任意应用通过右键「服务 → 采集到 Trove」入库，以及通过 trove:// 链接串联自动化流程。随时可在「设置 → 通用」重新打开此引导。"
                )
            )
        }
    }

    private func onboardingActionRow<Trailing: View>(
        symbol: String,
        tint: Color,
        title: String,
        subtitle: String,
        @ViewBuilder trailing: () -> Trailing
    ) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: symbol)
                .font(.body.weight(.semibold))
                .foregroundStyle(tint)
                .frame(width: 24, height: 24)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.primary)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            trailing()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    private func onboardingCalloutBanner(
        icon: String,
        tint: Color,
        title: String,
        message: String
    ) -> some View {
        let shape = RoundedRectangle(cornerRadius: TroveGlassTokens.cardRadius, style: .continuous)
        return HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .font(.callout)
                .foregroundStyle(tint)
                .padding(.top, 1)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.primary)
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(tint.opacity(reduceTransparency ? 0.14 : 0.08), in: shape)
        .overlay(
            shape
                .strokeBorder(tint.opacity(contrast == .increased ? 0.55 : 0.22), lineWidth: strokeWidth)
                .allowsHitTesting(false)
        )
    }

    // MARK: - Zone 3: Sticky Footer (Standard macOS Sheet Order + Esc / Return Contracts)

    private var footerSection: some View {
        HStack(spacing: 10) {
            Button(TroveL10n.t("onboarding.action.skip", fallback: "跳过引导"), role: .cancel) {
                onDismiss()
            }
            .keyboardShortcut(.cancelAction)

            Spacer()

            if currentStep.rawValue > 0 {
                Button(TroveL10n.t("onboarding.action.previous", fallback: "上一步")) {
                    if let prev = OnboardingStep(rawValue: currentStep.rawValue - 1) {
                        selectStep(prev)
                    }
                }
            }

            if let next = OnboardingStep(rawValue: currentStep.rawValue + 1) {
                Button(TroveL10n.t("onboarding.action.next", fallback: "继续")) {
                    selectStep(next)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            } else {
                Button(TroveL10n.t("onboarding.action.finish", fallback: "开始使用 Trove")) {
                    onDismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }
}

private struct OnboardingModeCardButton: View {
    let symbol: String
    let tint: Color
    let title: String
    let badge: String
    let points: [String]
    let cardFill: Color
    let cardBorder: Color
    let strokeWidth: CGFloat
    let action: () -> Void
    @ViewState private var isHovered: Bool = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: TroveGlassTokens.cardRadius, style: .continuous)
        Button(action: action) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: symbol)
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(tint)
                        .accessibilityHidden(true)
                    Spacer(minLength: 4)
                    Text(badge)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(tint)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(tint.opacity(0.14), in: Capsule())
                }

                HStack(spacing: 4) {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 2)
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(isHovered ? tint : Color.secondary.opacity(0.6))
                }

                VStack(alignment: .leading, spacing: 5) {
                    ForEach(points, id: \.self) { point in
                        Label {
                            Text(point)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.leading)
                                .fixedSize(horizontal: false, vertical: true)
                        } icon: {
                            Image(systemName: "checkmark")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(tint)
                        }
                    }
                }

                Spacer(minLength: 0)
            }
            .padding(12)
            .frame(maxWidth: .infinity, minHeight: 132, alignment: .topLeading)
            .background(isHovered ? TroveGlassTokens.innerCardHoverFill : cardFill, in: shape)
            .overlay(
                shape
                    .strokeBorder(isHovered ? tint.opacity(0.55) : cardBorder, lineWidth: isHovered ? max(1.0, strokeWidth) : strokeWidth)
                    .allowsHitTesting(false)
            )
            .contentShape(shape)
        }
        .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: true))
        .onHover { isHovered = $0 }
        .accessibilityLabel("\(title)，\(badge)")
    }
}
