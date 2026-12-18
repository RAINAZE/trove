import AppKit
import Foundation
import SwiftUI

// MARK: - Shared MCP UI Primitives

private struct MCPPrivacyStatPill: View, Equatable {
    let icon: String
    let title: String
    let folders: Int
    let assets: Int
    let tint: Color
    var useGlassWell: Bool = true

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.caption)
                .foregroundStyle(tint)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text(TroveL10n.f("mcp.priv.stat_fmt", fallback: "%d 文件夹 · %@ 资产", folders, TroveFormat.count(assets)))
                    .font(.caption.monospacedDigit().weight(.medium))
                    .foregroundStyle(.primary)
            }
            Spacer(minLength: 2)
        }
        .padding(.horizontal, useGlassWell ? 10 : 8)
        .padding(.vertical, useGlassWell ? 8 : 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            if useGlassWell {
                Color.clear.troveRecessedWell(cornerRadius: 8)
            } else {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.primary.opacity(0.045))
            }
        }
    }
}

private struct MCPStatusNoticeBox: View, Equatable {
    let icon: String
    let tint: Color
    let message: String

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: icon)
                .font(.caption)
                .foregroundStyle(tint)
                .padding(.top, 1)
            Text(message)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tint.opacity(0.085), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(tint.opacity(0.22), lineWidth: 0.5)
                .allowsHitTesting(false)
        )
    }
}

// MARK: - Dedicated Settings Pane: MCP 3.0 & AI Agent Integration (`SettingsTab.mcp`)

struct MCPSettingsTab: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var ingest: IngestManager
    @ObservedObject private var controller: MCPSettingsController
    @Environment(\.settingsSearchQuery) private var settingsSearchQuery

    @ViewState private var privacyStats: PrivacyFirewallStats = .empty
    @ViewState private var isLoadingPrivacy: Bool = false
    @ViewState private var showRawConfigPreview: Bool = false
    @ViewState private var showTCCGuide: Bool = false

    private static let searchSections: [(id: String, keywords: String)] = [
        ("service", "服务 状态 入口 命令 测试 语义 桥接 offline 离线"),
        ("permissions", "权限 只读 写入 allow-write propose 提案 审批 ocap toolset 工具集 allow-root 白名单 隐私防火墙 privacy 隐身 隔离"),
        ("clients", "客户端 claude desktop cursor code codex windsurf vscode antigravity raycast json toml 同步 sync 备份 backup 移除 权限 tcc"),
    ]

    init(appState: AppState) {
        self.appState = appState
        let activeIngest = WorkspaceWindowManager.shared.sharedHTTPIngestManager ?? appState.ingestManager
        self._ingest = ObservedObject(wrappedValue: activeIngest)
        self._controller = ObservedObject(wrappedValue: MCPSettingsController.shared)
    }

    private var execResolution: MCPExecutablePathResolution {
        controller.executableResolution()
    }

    private var effectiveLibraryPath: String? {
        appState.libraryPath.isEmpty ? nil : appState.libraryPath
    }

    private var previewJSON: String {
        controller.previewJSON(libraryPath: effectiveLibraryPath)
    }

    private var targetConfigExists: Bool {
        controller.targetConfigExists(for: controller.selectedClient)
    }

    private var hasTroveEntry: Bool {
        controller.hasTroveEntry(for: controller.selectedClient)
    }

    private var revealableConfigURL: URL? {
        controller.revealableConfigURL(for: controller.selectedClient)
    }

    private var privacyRefreshKey: String {
        "\(appState.libraryPath)|\(appState.aliveCount)|\(appState.folderPrivacy.count)|\(appState.folderPrivacy.values.filter(\.isRestricted).count)"
    }

    private var overviewFooter: String {
        if effectiveLibraryPath != nil {
            return TroveL10n.t("mcp.overview.footer_lib", fallback: "已自动带入当前资源库路径，核心工具可离线运行；开启本地采集服务后将自动启用本机语义检索桥接。")
        }
        return TroveL10n.t("mcp.overview.footer_nolib", fallback: "未打开资源库时将依赖运行中主程序自动发现当前库；离线使用请先打开目标资源库再写入配置。")
    }

    var body: some View {
        ScrollViewReader { proxy in
            Form {
                serviceOverviewSection
                    .id("service")
                permissionsAndPrivacySection
                    .id("permissions")
                clientIntegrationSection
                    .id("clients")
            }
            .formStyle(.grouped)
            .troveSettingsFormBottomInset(24)
            .onAppear {
                controller.refreshClientConfigProbe(libraryPath: effectiveLibraryPath)
                if let target = SettingsSearchMatcher.firstMatchingSectionId(query: settingsSearchQuery, sections: Self.searchSections) {
                    proxy.scrollTo(target, anchor: .top)
                }
            }
            .troveOnChange(of: effectiveLibraryPath) { _, next in
                controller.refreshClientConfigProbe(libraryPath: next)
            }
            .troveOnChange(of: settingsSearchQuery) { _, next in
                if let target = SettingsSearchMatcher.firstMatchingSectionId(query: next, sections: Self.searchSections) {
                    troveWithAnimation(.easeOut(duration: 0.18)) {
                        proxy.scrollTo(target, anchor: .top)
                    }
                }
            }
        }
        .task(id: privacyRefreshKey) {
            await reloadPrivacyStats()
        }
    }

    // MARK: - Section 1: Built-in MCP Service & Entrypoint

    private var serviceOverviewSection: some View {
        Section {
            LabeledContent(TroveL10n.t("mcp.proto.label", fallback: "服务状态")) {
                if ingest.serverState.isRunning {
                    AIStatusBadge(TroveL10n.t("mcp.badge.bridge_on", fallback: "内置就绪 · 语义桥接在线"), style: .active)
                } else if effectiveLibraryPath != nil {
                    AIStatusBadge(TroveL10n.t("mcp.badge.offline", fallback: "内置就绪（离线工具）"), style: .accent)
                } else {
                    AIStatusBadge(TroveL10n.t("mcp.badge.need_lib", fallback: "需先打开库或指定 --lib"), style: .warning)
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Text(TroveL10n.t("mcp.cmd.title", fallback: "原生原地入口命令"))
                    Spacer()
                    Button(
                        controller.isTestingEntrypoint
                            ? TroveL10n.t("mcp.cmd.testing", fallback: "测试中…")
                            : TroveL10n.t("mcp.cmd.test", fallback: "测试入口")
                    ) {
                        controller.testEntrypoint(appState: appState, libraryPath: effectiveLibraryPath)
                    }
                    .controlSize(.small)
                    .disabled(controller.isTestingEntrypoint)

                    Button(
                        controller.copiedCommandFeedback
                            ? TroveL10n.t("mcp.cmd.copied", fallback: "已复制")
                            : TroveL10n.t("mcp.cmd.copy", fallback: "复制命令")
                    ) {
                        controller.copyEntrypointCommand(appState: appState)
                    }
                    .controlSize(.small)
                }

                Text(controller.entrypointCommand(libraryPath: effectiveLibraryPath))
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .padding(.vertical, 2)

            if let pathWarn = execResolution.warningMessage {
                SettingsGroupedNotice(icon: "exclamationmark.triangle.fill", tint: .orange, message: pathWarn)
            }

            if let testRes = controller.lastTestResult {
                SettingsGroupedNotice(
                    icon: testRes.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill",
                    tint: testRes.ok ? .green : .orange,
                    message: testRes.message
                )
            }

            LabeledContent(TroveL10n.t("mcp.bridge.label", fallback: "语义检索桥接")) {
                if ingest.serverState.isRunning {
                    Text(verbatim: "127.0.0.1:\(String(ingest.activePort)) · \(appState.aiModels.activeSemanticPackId)")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                } else {
                    HStack(spacing: 8) {
                        Text(TroveL10n.t("mcp.bridge.off", fallback: "未开启本地采集服务"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Button(TroveL10n.t("mcp.bridge.enable", fallback: "前往开启")) {
                            appState.selectedSettingsTab = .ingest
                        }
                        .controlSize(.small)
                    }
                }
            }
        } header: {
            Text(TroveL10n.t("mcp.sec.service_v25", fallback: "内置 MCP 3.0 服务"))
        } footer: {
            Text(overviewFooter)
        }
    }

    // MARK: - Section 2: Permissions, OCap `propose_only` & Privacy Firewall

    private var permissionsAndPrivacySection: some View {
        let writesEnabled = controller.writePolicy.allowsWrite
        return Section {
            Picker(
                TroveL10n.t("mcp.policy.label", fallback: "读写权限模式"),
                selection: Binding(
                    get: { controller.writePolicy },
                    set: { controller.setWritePolicy($0, shouldPersist: appState.shouldPersistUserPreferences) }
                )
            ) {
                ForEach(MCPWritePolicy.allCases) { mode in
                    Text(mode.shortLabel).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .troveSettingsSearchHighlight(matching: "权限 只读 写入 allow-write \(TroveL10n.t("mcp.policy.label", fallback: "读写权限模式"))")

            Toggle(isOn: Binding(
                get: { controller.ocapProposeOnly },
                set: { controller.setOcapProposeOnly($0, shouldPersist: appState.shouldPersistUserPreferences, libHandle: appState.libHandle) }
            )) {
                SettingsRowLabel(
                    TroveL10n.t("mcp.ocap.propose_only.title", fallback: "默认仅提交待审提案（安全审批）"),
                    subtitle: writesEnabled
                        ? TroveL10n.t("mcp.ocap.propose_only.sub", fallback: "开启后外部 Agent 的标签与整理修改先进入待审队列，经你批准后才写入资源库")
                        : TroveL10n.t("mcp.ocap.propose_only.sub_readonly", fallback: "当前为只读模式；切换为「允许写入」后生效")
                )
            }
            .disabled(!writesEnabled)
            .opacity(writesEnabled ? 1.0 : 0.55)

            Picker(
                TroveL10n.t("mcp.toolset.label", fallback: "工具集分级"),
                selection: Binding(
                    get: { controller.toolset },
                    set: { controller.setToolset($0, shouldPersist: appState.shouldPersistUserPreferences) }
                )
            ) {
                ForEach(MCPToolset.allCases) { tier in
                    Text(tier.shortLabel).tag(tier)
                }
            }
            .pickerStyle(.segmented)
            .troveSettingsSearchHighlight(matching: "toolset 工具集 \(TroveL10n.t("mcp.toolset.label", fallback: "工具集分级"))")

            LabeledContent {
                Button(TroveL10n.t("mcp.roots.add_btn", fallback: "添加目录…")) {
                    controller.promptAddAllowRootPanel(appState: appState)
                }
                .controlSize(.small)
                .disabled(!writesEnabled)
            } label: {
                SettingsRowLabel(
                    TroveL10n.t("mcp.roots.title", fallback: "受控导出与回流白名单目录"),
                    subtitle: writesEnabled
                        ? TroveL10n.t("mcp.roots.subtitle", fallback: "限制外部 AI 代理仅在白名单目录内读写导出与回流文件")
                        : TroveL10n.t("mcp.roots.subtitle_readonly", fallback: "当前为只读模式；切换为「允许写入」后可授权导出与回流目录")
                )
            }
            .opacity(writesEnabled ? 1.0 : 0.55)

            ForEach(controller.allowRoots, id: \.self) { rootPath in
                HStack(spacing: 8) {
                    Image(systemName: "folder.fill")
                        .font(.caption)
                        .foregroundStyle(writesEnabled ? Color.accentColor : Color.secondary)
                    Text(TroveSettingsHelpers.abbreviatedPath(rootPath))
                        .font(.caption.monospaced())
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(rootPath)
                    Spacer(minLength: 6)
                    Button {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: rootPath)])
                    } label: {
                        Image(systemName: "arrow.up.forward.square").font(.caption)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(TroveL10n.t("action.reveal_finder", fallback: "在 Finder 中显示"))
                    .help(TroveL10n.t("action.reveal_finder", fallback: "在 Finder 中显示"))

                    Button(role: .destructive) {
                        controller.removeAllowRoot(rootPath, shouldPersist: appState.shouldPersistUserPreferences)
                    } label: {
                        Image(systemName: "xmark.circle.fill").font(.caption).foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(TroveL10n.t("mcp.roots.remove_help", fallback: "移除白名单目录"))
                    .help(TroveL10n.t("mcp.roots.remove_help", fallback: "移除白名单目录"))
                }
                .opacity(writesEnabled ? 1.0 : 0.6)
            }

            LabeledContent(TroveL10n.t("mcp.priv.title", fallback: "当前库隐私防火墙")) {
                if appState.libHandle == nil {
                    AIStatusBadge(TroveL10n.t("mcp.badge.no_lib", fallback: "未打开资源库"), style: .neutral)
                } else if isLoadingPrivacy {
                    ProgressView().controlSize(.small)
                } else if privacyStats.hasAnyRestriction {
                    AIStatusBadge(TroveL10n.t("mcp.priv.shielded", fallback: "已拦截保护"), style: .warning)
                } else {
                    AIStatusBadge(TroveL10n.t("mcp.priv.visible", fallback: "全库可见"), style: .active)
                }
            }

            if appState.libHandle != nil {
                HStack(spacing: 10) {
                    MCPPrivacyStatPill(
                        icon: "eye.slash",
                        title: TroveL10n.t("mcp.priv.mcp_hidden", fallback: "对 MCP 隐身"),
                        folders: privacyStats.mcpHiddenFolderCount,
                        assets: privacyStats.mcpHiddenAssetCount,
                        tint: privacyStats.mcpHiddenAssetCount > 0 || privacyStats.mcpHiddenFolderCount > 0 ? .orange : .secondary,
                        useGlassWell: false
                    )
                    MCPPrivacyStatPill(
                        icon: "nosign",
                        title: TroveL10n.t("mcp.priv.ai_blocked", fallback: "禁止 AI 索引"),
                        folders: privacyStats.aiBlockedFolderCount,
                        assets: privacyStats.aiBlockedAssetCount,
                        tint: privacyStats.aiBlockedAssetCount > 0 || privacyStats.aiBlockedFolderCount > 0 ? .orange : .secondary,
                        useGlassWell: false
                    )
                }
            }
        } header: {
            Text(TroveL10n.t("mcp.sec.privacy", fallback: "权限策略与隐私防火墙"))
        } footer: {
            Text(TroveL10n.t("mcp.priv.footer", fallback: "标记为「对 MCP Agent 隐藏」的文件夹执行引擎级零泄漏隔离；在侧边栏右键文件夹即可调整隐私边界。"))
        }
    }

    // MARK: - Section 3: One-Click Client Setup

    private var clientIntegrationSection: some View {
        let outdatedSet = Set(controller.outdatedClientsCache)
        let selectedNeedsSync = hasTroveEntry && outdatedSet.contains(controller.selectedClient)
        return Section {
            if !controller.outdatedClientsCache.isEmpty {
                let names = controller.outdatedClientsCache.map(\.displayName).joined(separator: TroveL10n.isEnglish ? ", " : "、")
                SettingsGroupedNotice(
                    icon: "arrow.triangle.2.circlepath.circle.fill",
                    tint: .orange,
                    message: TroveL10n.f(
                        "mcp.drift.notice",
                        fallback: "权限或配置已变更：%d 个已配置客户端（%@）需同步并重启客户端后生效。",
                        controller.outdatedClientsCache.count,
                        names
                    )
                ) {
                    Button(TroveL10n.t("mcp.drift.sync_now", fallback: "立即同步")) {
                        controller.syncAllConfiguredClients(appState: appState, libraryPath: effectiveLibraryPath)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
            }

            if !controller.configuredClientsCache.isEmpty {
                LabeledContent(TroveL10n.t("mcp.clients.configured_row", fallback: "已配置客户端")) {
                    FlowLayout(spacing: 6, lineSpacing: 6) {
                        ForEach(controller.configuredClientsCache) { client in
                            let isOutdated = outdatedSet.contains(client)
                            Button {
                                controller.selectClient(client)
                            } label: {
                                AIStatusBadge(
                                    isOutdated
                                        ? TroveL10n.f("mcp.clients.chip_outdated", fallback: "%@ · 待同步", client.displayName)
                                        : TroveL10n.f("mcp.clients.chip_synced", fallback: "%@ ✓", client.displayName),
                                    style: isOutdated ? .warning : .active
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }

            Picker(
                TroveL10n.t("mcp.clients.target", fallback: "目标 AI 客户端"),
                selection: Binding(
                    get: { controller.selectedClient },
                    set: { controller.selectClient($0) }
                )
            ) {
                ForEach(MCPClientKind.allCases) { client in
                    Label(client.displayName, systemImage: client.sfSymbol).tag(client)
                }
            }

            LabeledContent(TroveL10n.t("mcp.clients.config_file", fallback: "配置文件")) {
                VStack(alignment: .trailing, spacing: 2) {
                    Text(controller.selectedClient.displayConfigPath)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(
                        targetConfigExists
                            ? (hasTroveEntry
                                ? (selectedNeedsSync
                                    ? TroveL10n.t("mcp.cfg.exists_outdated", fallback: "已配置 trove（策略待同步）· 更新前保留原始 .bak 备份")
                                    : TroveL10n.t("mcp.cfg.exists_trove", fallback: "已配置 trove · 更新前保留原始 .bak 备份"))
                                : TroveL10n.t("mcp.cfg.exists_merge", fallback: "已有配置 · 安全合并并保留原始 .bak 备份"))
                            : TroveL10n.t("mcp.cfg.create_new", fallback: "首次写入 · 自动创建配置文件")
                    )
                    .font(.caption2)
                    .foregroundStyle(selectedNeedsSync ? .orange : (targetConfigExists ? .green : .secondary))
                }
            }

            if effectiveLibraryPath == nil {
                SettingsGroupedNotice(icon: "info.circle.fill", tint: .orange, message: MCPConfigManager.offlineNoLibraryWarning)
            }

            DisclosureGroup(
                TroveL10n.t("mcp.clients.preview_disclosure", fallback: "查看生成的配置片段"),
                isExpanded: $showRawConfigPreview
            ) {
                VStack(alignment: .leading, spacing: 6) {
                    ScrollView([.horizontal, .vertical]) {
                        Text(previewJSON)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                    }
                    .frame(height: 112)
                    .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6, style: .continuous))

                    Text(controller.selectedClient.usageNote)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
            }

            DisclosureGroup(
                TroveL10n.t("mcp.clients.tcc_disclosure", fallback: "macOS 磁盘权限排查提示"),
                isExpanded: $showTCCGuide
            ) {
                Text(MCPConfigManager.tccTroubleshootingNote)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 4)
            }

            FlowLayout(spacing: 8, lineSpacing: 8) {
                Button(TroveL10n.t("mcp.btn.write", fallback: "一键写入配置文件")) {
                    controller.writeSelectedClientConfig(appState: appState, libraryPath: effectiveLibraryPath)
                }
                .buttonStyle(.borderedProminent)

                if controller.configuredClientsCache.count > 1 {
                    Button(TroveL10n.f("mcp.btn.sync_all_configured", fallback: "同步全部已配置客户端 (%d)", controller.configuredClientsCache.count)) {
                        controller.syncAllConfiguredClients(appState: appState, libraryPath: effectiveLibraryPath)
                    }
                }

                Button(
                    controller.selectedClient.configFormat == .toml
                        ? (controller.copiedJSONFeedback ? TroveL10n.t("mcp.btn.copied_toml", fallback: "已复制 TOML") : TroveL10n.t("mcp.btn.copy_toml", fallback: "复制 TOML"))
                        : (controller.copiedJSONFeedback
                            ? TroveL10n.t("mcp.btn.copied_json", fallback: "已复制 JSON")
                            : TroveL10n.t("mcp.btn.copy_json", fallback: "复制 JSON"))
                ) {
                    controller.copyPreviewJSON(appState: appState, libraryPath: effectiveLibraryPath)
                }

                Button(TroveL10n.t("mcp.btn.remove", fallback: "移除配置"), role: .destructive) {
                    controller.removeSelectedClientConfig(appState: appState)
                }
                .disabled(!hasTroveEntry)

                if let fileURL = revealableConfigURL {
                    Button(TroveL10n.t("action.reveal_finder", fallback: "在 Finder 中显示")) {
                        NSWorkspace.shared.activateFileViewerSelecting([fileURL])
                    }
                }
            }
            .padding(.vertical, 2)

            if let msg = controller.lastActionMessage, !msg.isEmpty {
                SettingsGroupedNotice(
                    icon: controller.lastActionIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill",
                    tint: controller.lastActionIsError ? .orange : .green,
                    message: msg
                )
            }
        } header: {
            Text(TroveL10n.t("mcp.sec.clients", fallback: "一键配置 AI 客户端"))
        } footer: {
            Text(TroveL10n.t("mcp.clients.footer", fallback: "写入或移除前自动保留原始 .bak 备份，完整保留其他 MCP Server 配置。"))
        }
    }

    private func reloadPrivacyStats() async {
        guard appState.libHandle != nil else {
            privacyStats = .empty
            return
        }
        isLoadingPrivacy = true
        let stats = await appState.computePrivacyFirewallStats()
        privacyStats = stats
        isLoadingPrivacy = false
    }
}

// MARK: - Compact Embedded MCP Card (Used inside AIStudioSheet; Full Options Live in MCPSettingsTab)

struct MCPSettingsSection: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var ingest: IngestManager
    @ObservedObject private var controller: MCPSettingsController

    init(appState: AppState) {
        self.appState = appState
        let activeIngest = WorkspaceWindowManager.shared.sharedHTTPIngestManager ?? appState.ingestManager
        self._ingest = ObservedObject(wrappedValue: activeIngest)
        self._controller = ObservedObject(wrappedValue: MCPSettingsController.shared)
    }

    private var effectiveLibraryPath: String? {
        appState.libraryPath.isEmpty ? nil : appState.libraryPath
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            AISectionHeader(
                TroveL10n.t("mcp.card.title_v25", fallback: "内置 MCP 3.0 服务（AI Agent 接入）"),
                subtitle: TroveL10n.t("mcp.card.sub_v25", fallback: "原生本地服务 · 支持只读、提案审批与客户端一键写入")
            ) {
                if ingest.serverState.isRunning {
                    AIStatusBadge(TroveL10n.t("mcp.badge.bridge_on", fallback: "内置就绪 · 语义桥接在线"), style: .active)
                } else if effectiveLibraryPath != nil {
                    AIStatusBadge(TroveL10n.t("mcp.badge.offline", fallback: "内置就绪（离线工具）"), style: .accent)
                } else {
                    AIStatusBadge(TroveL10n.t("mcp.badge.need_lib", fallback: "需先打开库或指定 --lib"), style: .warning)
                }
            }

            AISurfaceCard(padded: false) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 10) {
                        Text(TroveL10n.t("mcp.card.policy", fallback: "MCP 读写权限"))
                            .font(.callout.weight(.medium))
                        Spacer(minLength: 8)
                        Picker(
                            "",
                            selection: Binding(
                                get: { controller.writePolicy },
                                set: { controller.setWritePolicy($0, shouldPersist: appState.shouldPersistUserPreferences) }
                            )
                        ) {
                            ForEach(MCPWritePolicy.allCases) { mode in
                                Text(mode.shortLabel).tag(mode)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .controlSize(.small)
                        .frame(width: 190)
                    }

                    Toggle(
                        TroveL10n.t("mcp.ocap.propose_only.title", fallback: "默认仅提交待审提案（安全审批）"),
                        isOn: Binding(
                            get: { controller.ocapProposeOnly },
                            set: { controller.setOcapProposeOnly($0, shouldPersist: appState.shouldPersistUserPreferences, libHandle: appState.libHandle) }
                        )
                    )
                    .controlSize(.small)
                    .disabled(!controller.writePolicy.allowsWrite)
                    .opacity(controller.writePolicy.allowsWrite ? 1.0 : 0.55)

                    AISurfaceDivider()

                    HStack(spacing: 8) {
                        Picker(
                            "",
                            selection: Binding(
                                get: { controller.selectedClient },
                                set: { controller.selectClient($0) }
                            )
                        ) {
                            ForEach(MCPClientKind.allCases) { client in
                                Label(client.displayName, systemImage: client.sfSymbol).tag(client)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .controlSize(.small)
                        .frame(maxWidth: 180)

                        Button {
                            controller.writeSelectedClientConfig(appState: appState, libraryPath: effectiveLibraryPath)
                        } label: {
                            Label(TroveL10n.t("mcp.btn.write", fallback: "一键写入配置"), systemImage: "square.and.arrow.down.on.square")
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)

                        Button(
                            controller.isTestingEntrypoint
                                ? TroveL10n.t("mcp.cmd.testing", fallback: "测试中…")
                                : TroveL10n.t("mcp.cmd.test", fallback: "测试入口")
                        ) {
                            controller.testEntrypoint(appState: appState, libraryPath: effectiveLibraryPath)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(controller.isTestingEntrypoint)

                        Spacer(minLength: 4)

                        Button(TroveL10n.t("mcp.card.open_full_settings", fallback: "更多设置…")) {
                            appState.openSettings(tab: .mcp)
                        }
                        .buttonStyle(.borderless)
                        .controlSize(.small)
                    }

                    if let msg = controller.lastActionMessage, !msg.isEmpty {
                        MCPStatusNoticeBox(
                            icon: controller.lastActionIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill",
                            tint: controller.lastActionIsError ? .orange : .green,
                            message: msg
                        ).equatable()
                    } else if let testRes = controller.lastTestResult {
                        MCPStatusNoticeBox(
                            icon: testRes.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill",
                            tint: testRes.ok ? .green : .orange,
                            message: testRes.message
                        ).equatable()
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
            }
        }
        .onAppear {
            controller.refreshClientConfigProbe(libraryPath: effectiveLibraryPath)
        }
    }
}
