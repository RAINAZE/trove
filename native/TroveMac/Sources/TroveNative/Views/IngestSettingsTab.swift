import AppKit
import SwiftUI

// MARK: - Settings Pane: Capture & Watch Folders (`SettingsTab.ingest`)

struct IngestSettingsTab: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var ingest: IngestManager
    @ObservedObject private var cliInstaller = TroveCLIInstaller.shared
    @Environment(\.settingsSearchQuery) private var settingsSearchQuery

    @ViewState private var portDraft: String = "8770"
    @ViewState private var defaultTagsDraft: String = ""
    @ViewState private var defaultTagsCommitTask: Task<Void, Never>? = nil
    @ViewState private var showPairingPopover: Bool = false
    @ViewState private var showManualToken: Bool = false
    @ViewState private var revealToken: Bool = false
    @ViewState private var copiedTokenFeedback: Bool = false
    @ViewState private var copiedExtURLFeedback: Bool = false
    @ViewState private var localPortWarning: String? = nil
    @ViewState private var showAutomationRoutes: Bool = false
    @ViewState private var unavailableRuleIds: Set<String> = []

    // On-demand 6-digit PIN request feedback (live PIN & countdown live on `IngestManager`)
    @ViewState private var isRequestingPairingPIN: Bool = false
    @ViewState private var pairingPINError: String? = nil
    @ViewState private var copiedPINFeedback: Bool = false

    init(appState: AppState) {
        self.appState = appState
        let activeIngest = WorkspaceWindowManager.shared.sharedHTTPIngestManager ?? appState.ingestManager
        self._ingest = ObservedObject(wrappedValue: activeIngest)
    }

    private var watchRulesPathSignature: String {
        ingest.watchRules.map { "\($0.id)|\($0.dir)" }.joined(separator: ";")
    }

    private static let searchSections: [(id: String, keywords: String)] = [
        ("ext", "采集 ingest 浏览器扩展 extension chrome arc edge 端口 port 8770 127.0.0.1 配对码 pin 配对 pair token 令牌 归档 文件夹 folder 自动标签"),
        ("watch", "监控 watch 文件夹 folder 复制 移动 目录 自动导入 缺失 missing relocate 重新定位"),
        ("automation", "raycast 快捷指令 shortcuts 自动化 automation url trove:// services 服务 菜单 共享"),
    ]

    var body: some View {
        ScrollViewReader { proxy in
            Form {
                browserExtensionSection
                    .id("ext")
                watchFolderSection
                    .id("watch")
                systemServicesAndAutomationSection
                    .id("automation")
            }
            .formStyle(.grouped)
            .troveSettingsFormBottomInset(24)
            .onAppear {
                portDraft = "\(ingest.preferredPort)"
                defaultTagsDraft = ingest.defaultTags.joined(separator: ", ")
                localPortWarning = nil
                ingest.syncActivePairingPINFromRuntime()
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
        .task(id: watchRulesPathSignature) {
            await probeWatchRuleAvailability()
        }
        .troveOnChange(of: ingest.preferredPort) { _, newPort in
            let s = "\(newPort)"
            if portDraft != s { portDraft = s }
        }
        .troveOnChange(of: ingest.defaultTags) { _, newTags in
            let joined = newTags.joined(separator: ", ")
            if TroveFormat.parseTags(defaultTagsDraft) != newTags {
                defaultTagsDraft = joined
            }
        }
        .onDisappear {
            defaultTagsCommitTask?.cancel()
            defaultTagsCommitTask = nil
            let parsed = TroveFormat.parseTags(defaultTagsDraft)
            if parsed != ingest.defaultTags {
                ingest.setDefaultTags(parsed)
            }
        }
    }

    // MARK: - Section 1: Browser Extension Capture & 6-Digit Pairing PIN

    private var serverStatusBadge: some View {
        Group {
            switch ingest.serverState {
            case .running(let port, let isFallback):
                if isFallback {
                    AIStatusBadge(
                        TroveL10n.f("ingest.badge.fallback", fallback: "端口已回落 · 127.0.0.1:%@", String(port)),
                        style: .warning
                    )
                } else {
                    AIStatusBadge(
                        TroveL10n.f("ingest.badge.running", fallback: "运行中 · 127.0.0.1:%@", String(port)),
                        style: .active
                    )
                }
            case .stopped:
                AIStatusBadge(TroveL10n.t("ingest.badge.stopped", fallback: "已停用"), style: .neutral)
            case .failed:
                AIStatusBadge(TroveL10n.t("ingest.badge.failed", fallback: "启动异常"), style: .warning)
            }
        }
    }

    private var browserExtensionSection: some View {
        let portSubtitle: String = {
            if ingest.isFallbackPort, let active = ingest.serverState.activePort {
                return TroveL10n.f("ingest.port.fallback", fallback: "首选端口 %@ 被占用，已自动回落至 %@", String(ingest.preferredPort), String(active))
            }
            if let warn = localPortWarning { return warn }
            return TroveL10n.t("ingest.port.sub", fallback: "默认 8770，冲突时自动顺延尝试相邻端口")
        }()
        let portSubtitleColor: Color = (ingest.isFallbackPort || localPortWarning != nil) ? .orange : .secondary
        let portDraftMatches = portDraft.trimmingCharacters(in: .whitespacesAndNewlines) == "\(ingest.preferredPort)"
        let canRetryServer = ingest.httpEnabled && !ingest.serverState.isRunning

        return Section {
            if case .failed(let err) = ingest.serverState, !err.isEmpty {
                SettingsGroupedNotice(icon: "exclamationmark.triangle.fill", tint: .orange, message: err)
            }

            Toggle(isOn: Binding(
                get: { ingest.httpEnabled },
                set: { ingest.setHTTPEnabled($0) }
            )) {
                HStack(spacing: 8) {
                    SettingsRowLabel(
                        TroveL10n.t("ingest.ext.enable_title", fallback: "启用本地采集服务"),
                        subtitle: TroveL10n.t("ingest.ext.enable_sub", fallback: "供浏览器扩展直连入库，同时为 MCP 提供语义检索桥接")
                    )
                    Spacer(minLength: 8)
                    serverStatusBadge
                }
            }

            LabeledContent {
                HStack(spacing: 6) {
                    Text("127.0.0.1 :")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                    TextField("8770", text: $portDraft)
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .font(.caption.monospacedDigit())
                        .multilineTextAlignment(.trailing)
                        .frame(width: 72)
                        .onSubmit { commitPortDraft() }
                    Button(
                        (portDraftMatches && canRetryServer)
                            ? TroveL10n.t("ingest.retry", fallback: "重试")
                            : TroveL10n.t("common.apply", fallback: "应用")
                    ) {
                        commitPortDraft()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(portDraftMatches && !canRetryServer)
                }
            } label: {
                SettingsRowLabel(
                    TroveL10n.t("ingest.port.title", fallback: "首选监听端口"),
                    subtitle: portSubtitle,
                    subtitleColor: portSubtitleColor
                )
            }

            LabeledContent {
                SearchableFolderPicker(
                    folders: appState.writableFolders,
                    checkedFolderIds: ingest.defaultFolderId.map { [$0] },
                    noneOptionTitle: TroveL10n.t("ingest.folder.root_none", fallback: "库根目录（未分类）"),
                    isNoneSelected: ingest.defaultFolderId == nil,
                    onSelectNone: { ingest.setDefaultFolderId(nil) },
                    arrowEdge: .bottom,
                    isDisabled: appState.libHandle == nil
                ) { folder in
                    ingest.setDefaultFolderId(folder.id)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: ingest.defaultFolderId == nil ? "tray" : "folder.fill")
                            .font(.caption)
                            .foregroundStyle(ingest.defaultFolderId == nil ? Color.secondary : Color.accentColor)
                        Text(folderTitle(for: ingest.defaultFolderId))
                            .font(.callout)
                            .lineLimit(1)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            } label: {
                SettingsRowLabel(
                    TroveL10n.t("ingest.folder.title", fallback: "默认归档文件夹"),
                    subtitle: TroveL10n.t("ingest.folder.sub", fallback: "扩展未指定目标文件夹时自动归入该目录")
                )
            }

            LabeledContent {
                TextField(
                    "",
                    text: $defaultTagsDraft,
                    prompt: Text(TroveL10n.t("ingest.tags.ph", fallback: "如：参考, 灵感"))
                )
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .multilineTextAlignment(.leading)
                .frame(width: 220)
                .accessibilityLabel(TroveL10n.t("ingest.tags.title", fallback: "默认采集标签"))
                .onSubmit { commitDefaultTags() }
                .troveOnChange(of: defaultTagsDraft) { _, newVal in
                    defaultTagsCommitTask?.cancel()
                    let parsed = TroveFormat.parseTags(newVal)
                    guard parsed != ingest.defaultTags else { return }
                    defaultTagsCommitTask = Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 400_000_000)
                        guard !Task.isCancelled else { return }
                        if parsed != ingest.defaultTags {
                            ingest.setDefaultTags(parsed)
                        }
                    }
                }
            } label: {
                SettingsRowLabel(
                    TroveL10n.t("ingest.tags.title", fallback: "默认采集标签"),
                    subtitle: TroveL10n.t("ingest.tags.sub", fallback: "逗号分隔，每次扩展采集自动追加")
                )
            }

            Toggle(isOn: Binding(
                get: { ingest.tokenRequired },
                set: { ingest.setTokenRequired($0) }
            )) {
                SettingsRowLabel(
                    TroveL10n.t("ingest.token.title", fallback: "要求本地配对令牌"),
                    subtitle: TroveL10n.t("ingest.token.sub", fallback: "开启后仅已配对的本机扩展可写入素材；默认关闭，免配置即用")
                )
            }

            // Contextual 6-Digit Pairing PIN Card: shown when pairing protection is enabled or a live PIN was requested
            if ingest.tokenRequired || ingest.activePairingPIN != nil {
                pairingPINCardRow
            }

            if ingest.tokenRequired {
                DisclosureGroup(
                    TroveL10n.t("ingest.token.manual_disclosure", fallback: "手动配对令牌（备用）"),
                    isExpanded: $showManualToken
                ) {
                    HStack(spacing: 8) {
                        Image(systemName: "key.fill")
                            .font(.caption)
                            .foregroundStyle(Color.accentColor)
                        Text(displayedToken)
                            .font(.caption.monospaced())
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                        Spacer(minLength: 6)
                        Button {
                            revealToken.toggle()
                        } label: {
                            Image(systemName: revealToken ? "eye.slash" : "eye")
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel(revealToken ? TroveL10n.t("ingest.token.hide_help", fallback: "隐藏配对码") : TroveL10n.t("ingest.token.show_help", fallback: "显示配对码"))
                        .help(revealToken ? TroveL10n.t("ingest.token.hide_help", fallback: "隐藏配对码") : TroveL10n.t("ingest.token.show_help", fallback: "显示配对码"))

                        Button(copiedTokenFeedback ? TroveL10n.t("ingest.copied", fallback: "已复制") : TroveL10n.t("common.copy", fallback: "复制")) {
                            ingest.copyAuthTokenToPasteboard()
                            copiedTokenFeedback = true
                            Task {
                                try? await Task.sleep(nanoseconds: 1_500_000_000)
                                copiedTokenFeedback = false
                            }
                        }
                        .controlSize(.small)

                        Button(TroveL10n.t("action.reset", fallback: "重置")) {
                            ingest.regenerateAuthToken()
                        }
                        .controlSize(.small)
                        .help(TroveL10n.t("ingest.token.reset_help", fallback: "生成新的 32 字节随机配对码"))
                    }
                    .padding(.vertical, 4)
                }
            }

            LabeledContent {
                Button(TroveL10n.t("ingest.ui.s2.rules.edit_btn", fallback: "编辑规则…")) {
                    openOrCreateCollectRulesFile()
                }
                .controlSize(.small)
                .help(TroveL10n.f("ingest.ui.s2.rules.edit_help", fallback: "创建（如不存在）并打开 %@", TroveSettingsHelpers.abbreviatedPath(TrovePaths.collectRulesFile().path)))
            } label: {
                SettingsRowLabel(
                    TroveL10n.t("ingest.ui.s2.rules.title", fallback: "原图放大规则 (collect-rules.json)"),
                    subtitle: TroveL10n.t("ingest.ui.s2.rules.subtitle", fallback: "内置支持常见站点，保存自定义规则后自动生效")
                )
            }

            HStack(spacing: 8) {
                Button(
                    ingest.isTestingConnection
                        ? TroveL10n.t("ingest.testing", fallback: "测试中…")
                        : TroveL10n.t("ingest.test_conn", fallback: "测试连接")
                ) {
                    Task { _ = await ingest.testConnection() }
                }
                .disabled(ingest.isTestingConnection || !ingest.serverState.isRunning)

                Button(TroveL10n.t("ingest.pair.btn", fallback: "配对说明…")) {
                    showPairingPopover.toggle()
                }
                .popover(isPresented: $showPairingPopover, arrowEdge: .bottom) {
                    pairingGuidePopover
                }

                Spacer(minLength: 6)

                if let health = ingest.lastHealthResult {
                    if health.ok {
                        HStack(spacing: 4) {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(.green)
                            let libSuffix = health.libraryName.flatMap { $0.isEmpty ? nil : " · \($0)" } ?? ""
                            Text(TroveL10n.f("ingest.health.ok", fallback: "已连通 · %.1f ms", health.latencyMs) + libSuffix)
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    } else {
                        HStack(spacing: 4) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.caption)
                                .foregroundStyle(.orange)
                            Text(health.errorMessage ?? TroveL10n.t("ingest.health.failed", fallback: "连接失败"))
                                .font(.caption)
                                .foregroundStyle(.orange)
                                .lineLimit(1)
                        }
                    }
                }
            }
        } header: {
            Text(TroveL10n.t("ingest.ext.sec", fallback: "浏览器扩展与本地采集"))
        } footer: {
            Text(TroveL10n.t("ingest.ext.footer", fallback: "仅绑定本机回环接口，强制来源校验与零跨域暴露。"))
        }
    }

    // MARK: - 6-Digit Pairing PIN Card

    private var pairingPINCardRow: some View {
        let livePIN = ingest.activePairingPIN
        let remaining = ingest.pairingPINSecondsRemaining
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 10) {
                SettingsRowLabel(
                    TroveL10n.t("ingest.pin.title", fallback: "6 位快捷配对 PIN 码"),
                    subtitle: TroveL10n.t("ingest.pin.subtitle", fallback: "在浏览器扩展弹窗输入 6 位一次性 PIN 码即可完成安全配对，无需手动复制长令牌")
                )
                Spacer(minLength: 8)
                Button(
                    livePIN == nil
                        ? TroveL10n.t("ingest.pin.generate", fallback: "生成 PIN 码")
                        : TroveL10n.t("ingest.pin.refresh", fallback: "刷新")
                ) {
                    requestNewPairingPIN()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(!ingest.httpEnabled || !ingest.serverState.isRunning || isRequestingPairingPIN)
            }

            if let pin = livePIN, remaining > 0 {
                HStack(spacing: 12) {
                    Text(IngestManager.formatPairingPIN(pin))
                        .font(.title3.weight(.semibold).monospaced())
                        .tracking(2)
                        .foregroundStyle(Color.accentColor)
                        .textSelection(.enabled)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(TroveL10n.f("ingest.pin.expires", fallback: "%d 秒后失效", remaining))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                        if let client = ingest.pairingPINClient, !client.isEmpty, client != "TroveMacSettings" {
                            Text(TroveL10n.t("ingest.pin.requested_by_ext", fallback: "已响应浏览器扩展配对请求"))
                                .font(.caption2)
                                .foregroundStyle(Color.accentColor)
                        }
                    }

                    Spacer(minLength: 4)

                    Button(copiedPINFeedback ? TroveL10n.t("ingest.copied", fallback: "已复制") : TroveL10n.t("common.copy", fallback: "复制")) {
                        TrovePasteboard.copy(pin)
                        copiedPINFeedback = true
                        Task { @MainActor in
                            try? await Task.sleep(nanoseconds: 1_500_000_000)
                            copiedPINFeedback = false
                        }
                    }
                    .controlSize(.small)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            } else if let errMsg = pairingPINError, !errMsg.isEmpty {
                SettingsGroupedNotice(
                    icon: "exclamationmark.triangle.fill",
                    tint: .orange,
                    message: errMsg
                ) {
                    Button(TroveL10n.t("common.retry", fallback: "重试")) {
                        requestNewPairingPIN()
                    }
                    .controlSize(.small)
                    .disabled(!ingest.httpEnabled || !ingest.serverState.isRunning || isRequestingPairingPIN)
                }
            }
        }
        .padding(.vertical, 2)
    }

    private func requestNewPairingPIN() {
        guard !isRequestingPairingPIN else { return }
        guard ingest.httpEnabled, let activePort = ingest.serverState.activePort else {
            ingest.clearPairingPIN()
            pairingPINError = TroveL10n.t("ingest.pin.err_server_stopped", fallback: "本地采集服务未运行，请先启用服务后再生成 PIN 码。")
            return
        }
        isRequestingPairingPIN = true
        pairingPINError = nil
        Task { @MainActor in
            defer { isRequestingPairingPIN = false }
            // Align with Rust contract: POST /api/pair/request issues the 6-digit PIN in-memory
            // without echoing it over HTTP; Rust emits EVENT_PAIRING_PIN_ISSUED and status snapshot exposes it.
            let requestedTTL = await Self.requestServerPairingPIN(port: activePort)
            ingest.syncActivePairingPINFromRuntime()
            if ingest.activePairingPIN != nil {
                pairingPINError = nil
                return
            }
            if let snap = ingest.statusSnapshot() {
                let root = (snap["data"] as? [String: Any]) ?? snap
                if var pairing = root["pairing"] as? [String: Any],
                   let pin = pairing["pin"] as? String,
                   pin.count == 6
                {
                    if pairing["ttlSeconds"] == nil, let ttl = requestedTTL {
                        pairing["ttlSeconds"] = ttl
                    }
                    ingest.applyPairingStatusDict(pairing, notifyExternal: false)
                    pairingPINError = nil
                    return
                }
            }
            // Never fabricate a fake local PIN that the HTTP server will reject; surface an actionable retry error.
            ingest.clearPairingPIN()
            pairingPINError = TroveL10n.t("ingest.pin.err_unavailable", fallback: "未能从本地采集服务获取有效 PIN 码，请确认服务在线后重试。")
        }
    }

    private nonisolated static func requestServerPairingPIN(port: UInt16) async -> Int? {
        guard let url = URL(string: "http://127.0.0.1:\(port)/api/pair/request") else { return nil }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 1.2
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data("{\"client\":\"TroveMacSettings\"}".utf8)
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return nil }
        let d = (json["data"] as? [String: Any]) ?? json
        return (d["ttlSeconds"] as? NSNumber)?.intValue ?? (d["ttl_seconds"] as? NSNumber)?.intValue
    }

    private var displayedToken: String {
        let tok = ingest.authToken
        guard !tok.isEmpty else { return TroveL10n.t("ingest.token.empty", fallback: "（尚未生成）") }
        if revealToken || tok.count <= 10 { return tok }
        return "\(tok.prefix(4))••••••••\(tok.suffix(4))"
    }

    private var pairingGuidePopover: some View {
        let displayPort = ingest.serverState.activePort ?? ingest.preferredPort
        let hasExtDir = IngestManager.hasBundledOrLocalExtension()

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "puzzlepiece.extension.fill")
                    .foregroundStyle(Color.accentColor)
                Text(TroveL10n.t("ingest.pair.title", fallback: "浏览器扩展配对说明"))
                    .font(.headline)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text(TroveL10n.t("ingest.pair.step1", fallback: "1. 打开 chrome://extensions（或 Arc / Edge 扩展页）并开启右上角「开发者模式」。"))
                Text(TroveL10n.t("ingest.pair.step2", fallback: "2. 点按下方按钮打开内置扩展目录，在浏览器中点按「加载已解压的扩展程序」并选择该文件夹。"))
                Text(TroveL10n.f("ingest.pair.step3", fallback: "3. 扩展将自动发现本机 127.0.0.1:%@ 上的 Trove 服务；如需配对，输入上方 6 位 PIN 码即可。", String(displayPort)))
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

            Divider()

            HStack(spacing: 8) {
                Button(TroveL10n.t("ingest.pair.reveal_ext", fallback: "打开浏览器扩展目录")) {
                    ingest.revealExtensionDirectory()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(!hasExtDir)

                Button(
                    copiedExtURLFeedback
                        ? TroveL10n.t("ingest.copied", fallback: "已复制")
                        : TroveL10n.t("ingest.pair.copy_ext_url", fallback: "复制扩展页地址")
                ) {
                    TrovePasteboard.copy("chrome://extensions")
                    copiedExtURLFeedback = true
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 1_500_000_000)
                        copiedExtURLFeedback = false
                    }
                }
                .controlSize(.small)
                .help("chrome://extensions")

                Spacer()
            }

            if !hasExtDir {
                Text(TroveL10n.t("ingest.pair.no_ext", fallback: "当前安装包未包含内置浏览器扩展，请更新官方安装包。"))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(14)
        .frame(width: 360)
    }

    // MARK: - Section 2: Watch Folders

    private var watchFolderSection: some View {
        let latestWatch = ingest.recentIngests.first(where: { $0.source == "watch" }) ?? ingest.recentIngests.first

        return Section {
            if let err = ingest.lastErrorMessage, !err.isEmpty {
                SettingsGroupedNotice(icon: "exclamationmark.triangle.fill", tint: .orange, message: err)
            }

            Toggle(isOn: Binding(
                get: { ingest.watchEnabled },
                set: { ingest.setWatchEnabled($0) }
            )) {
                SettingsRowLabel(
                    TroveL10n.t("ingest.watch.enable_title", fallback: "启用本地目录监控"),
                    subtitle: TroveL10n.t("ingest.watch.enable_sub", fallback: "自动导入新落盘素材，跳过未完成临时文件，不回溯历史旧文件")
                )
            }
            .disabled(appState.libHandle == nil)

            if !ingest.watchEnabled && !ingest.watchRules.isEmpty {
                SettingsGroupedNotice(
                    icon: "pause.circle.fill",
                    tint: .orange,
                    message: TroveL10n.f("ingest.watch.disabled_notice", fallback: "目录监控总开关已关闭，以下 %d 条规则暂不生效。", ingest.watchRules.count)
                )
            }

            if ingest.sessionIngestedCount > 0 || latestWatch != nil {
                let activityMsg: String = {
                    if let latest = latestWatch {
                        return TroveL10n.f(
                            "ingest.watch.session_activity_latest",
                            fallback: "本次会话已自动入库 %d 项 · 最近：%@",
                            max(1, ingest.sessionIngestedCount),
                            latest.name
                        )
                    }
                    return TroveL10n.f(
                        "ingest.watch.session_activity_count",
                        fallback: "本次会话已自动入库 %d 项",
                        ingest.sessionIngestedCount
                    )
                }()
                SettingsGroupedNotice(
                    icon: "checkmark.circle.fill",
                    tint: .green,
                    message: activityMsg
                )
            }

            if ingest.watchRules.isEmpty {
                Text(TroveL10n.t("ingest.watch.empty", fallback: "尚未添加监控文件夹。点按下方「添加监控文件夹…」选择下载或导出目录。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(ingest.watchRules) { rule in
                    WatchFolderRuleRow(
                        rule: rule,
                        isDirectoryUnavailable: unavailableRuleIds.contains(rule.id),
                        appState: appState,
                        ingest: ingest
                    )
                }
            }

            HStack(spacing: 8) {
                Button(TroveL10n.t("ingest.watch.add", fallback: "添加监控文件夹…")) {
                    ingest.promptAddWatchFolderPanel()
                }
                .disabled(appState.libHandle == nil)

                if ingest.watchEnabled && !ingest.watchRules.isEmpty {
                    Button(TroveL10n.t("ingest.watch.scan_all", fallback: "立即扫描全部")) {
                        _ = ingest.scanWatchFoldersNow()
                    }
                    .disabled(ingest.isScanningWatch || appState.libHandle == nil || !appState.isWritable)
                }
            }
        } header: {
            Text(TroveL10n.t("ingest.watch.sec", fallback: "监控文件夹"))
        } footer: {
            Text(TroveL10n.t("ingest.watch.footer", fallback: "目录监控仅在新文件写入完成后触发入库；外部 AI 客户端接入请在「MCP 服务」配置。"))
        }
    }

    // MARK: - Section 3: System Services & `trove://` Automation Routes

    private var systemServicesAndAutomationSection: some View {
        let routeTemplates: [(title: String, uri: String)] = [
            (TroveL10n.t("ingest.auto.route_search", fallback: "检索素材"), "trove://search?q="),
            (TroveL10n.t("ingest.auto.route_collect", fallback: "采集链接"), "trove://collect?url="),
            (TroveL10n.t("ingest.auto.route_clip", fallback: "剪藏文本 / Prompt"), "trove://clip?text="),
            (TroveL10n.t("ingest.auto.route_capture", fallback: "截屏入库"), "trove://capture?mode=selection"),
        ]
        let cliReady = cliInstaller.status.isInstalledForTrove
        let hasRaycastDir = IngestManager.hasBundledOrLocalRaycastExtension()

        return Section {
            LabeledContent {
                AIStatusBadge(TroveL10n.t("ingest.auto.services_ready", fallback: "已注册"), style: .active)
            } label: {
                SettingsRowLabel(
                    TroveL10n.t("ingest.auto.services_title", fallback: "系统右键「服务 → 采集到 Trove」"),
                    subtitle: TroveL10n.t("ingest.auto.services_sub", fallback: "在 Finder、Safari 与文本应用中直接采集文件、链接或文本")
                )
            }

            LabeledContent {
                HStack(spacing: 8) {
                    if cliReady {
                        AIStatusBadge(TroveL10n.t("ingest.raycast.cli_ready", fallback: "CLI 就绪"), style: .active)
                    } else {
                        Button(TroveL10n.t("ingest.raycast.install_cli", fallback: "前往安装 CLI…")) {
                            appState.selectedSettingsTab = .general
                        }
                        .controlSize(.small)
                    }
                    if hasRaycastDir {
                        Button(TroveL10n.t("ingest.raycast.reveal", fallback: "打开扩展目录")) {
                            ingest.revealRaycastExtensionDirectory()
                        }
                        .controlSize(.small)
                    }
                }
            } label: {
                SettingsRowLabel(
                    TroveL10n.t("ingest.raycast.title", fallback: "Raycast 快捷扩展"),
                    subtitle: TroveL10n.t("ingest.raycast.sub", fallback: "通过 Raycast 检索素材、采集链接或触发截屏；需要本机 trove 命令行工具支持")
                )
            }

            DisclosureGroup(
                TroveL10n.t("ingest.auto.routes_title", fallback: "自动化 URL 路由（Raycast / 快捷指令 / 脚本）"),
                isExpanded: $showAutomationRoutes
            ) {
                Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 6) {
                    ForEach(routeTemplates, id: \.uri) { item in
                        GridRow {
                            Text(item.title)
                                .font(.caption.weight(.medium))
                                .frame(minWidth: 112, alignment: .leading)
                            Text(item.uri)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Button(TroveL10n.t("common.copy", fallback: "复制")) {
                                TrovePasteboard.copy(item.uri)
                                appState.showToast(TroveL10n.f("ingest.auto.copied_uri", fallback: "已复制 %@", item.uri))
                            }
                            .controlSize(.small)
                        }
                    }
                }
                .padding(.vertical, 2)
            }
        } header: {
            Text(TroveL10n.t("ingest.auto.section", fallback: "macOS 系统服务与自动化"))
        } footer: {
            Text(TroveL10n.t("ingest.auto.footer", fallback: "所有系统服务与 URL 路由均受隐私遮罩、私密空间锁与只读库守卫保护。"))
        }
    }

    // MARK: - Helpers

    private func probeWatchRuleAvailability() async {
        let pairs = ingest.watchRules.map { ($0.id, $0.dir) }
        guard !pairs.isEmpty else {
            unavailableRuleIds = []
            return
        }
        let missing = await Task.detached(priority: .utility) {
            var bad = Set<String>()
            let fm = FileManager.default
            for (id, dir) in pairs {
                var isDir: ObjCBool = false
                if !fm.fileExists(atPath: dir, isDirectory: &isDir) || !isDir.boolValue {
                    bad.insert(id)
                }
            }
            return bad
        }.value
        unavailableRuleIds = missing
    }

    private func folderTitle(for folderId: String?) -> String {
        guard let fid = folderId, !fid.isEmpty else {
            return TroveL10n.t("ingest.folder.uncat", fallback: "未分类")
        }
        return appState.flatFolders.first(where: { $0.id == fid })?.name
            ?? TroveL10n.t("ingest.folder.selected", fallback: "已选文件夹")
    }

    private func commitPortDraft() {
        let trimmed = portDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let num = Int(trimmed), (1024...65535).contains(num) else {
            localPortWarning = TroveL10n.t("ingest.port.invalid", fallback: "请输入 1024–65535 之间的有效端口号")
            return
        }
        localPortWarning = nil
        ingest.setPreferredPort(UInt16(num))
    }

    private func commitDefaultTags() {
        defaultTagsCommitTask?.cancel()
        defaultTagsCommitTask = nil
        ingest.setDefaultTags(TroveFormat.parseTags(defaultTagsDraft))
    }

    private func openOrCreateCollectRulesFile() {
        let rulesURL = TrovePaths.collectRulesFile()
        let fm = FileManager.default
        if !fm.fileExists(atPath: rulesURL.path) {
            let rulesNote = TroveL10n.t(
                "ingest.ui.s2.rules.template_note",
                fallback: "Trove 原图放大规则（保存后热重载生效）。在 rules 数组中添加自定义站点规则。"
            )
            let template = """
            {
              "_note": "\(rulesNote)",
              "_example": {
                "name": "my-site",
                "match": "^https?://cdn\\\\.example\\\\.com/",
                "sub": ["_thumb\\\\.(jpg|png|webp)$", ".$1"],
                "strip": "?",
                "referer": "https://example.com/"
              },
              "rules": []
            }
            """
            do {
                try fm.createDirectory(at: rulesURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data((template + "\n").utf8).write(to: rulesURL, options: .atomic)
            } catch {
                appState.showToast(
                    TroveL10n.f("ingest.ui.s2.rules.create_failed", fallback: "创建 collect-rules.json 失败：%@", error.localizedDescription),
                    severity: .warning
                )
                return
            }
        }
        if !NSWorkspace.shared.open(rulesURL) {
            NSWorkspace.shared.activateFileViewerSelecting([rulesURL])
        }
    }
}

// MARK: - Compact Watch Folder Rule Row

private struct WatchFolderRuleRow: View {
    let rule: WatchFolderRule
    let isDirectoryUnavailable: Bool
    @ObservedObject var appState: AppState
    @ObservedObject var ingest: IngestManager

    @ViewState private var tagsDraft: String = ""
    @ViewState private var tagCommitTask: Task<Void, Never>? = nil
    @ViewState private var showDeleteConfirm: Bool = false
    @ViewState private var showMoveModeConfirm: Bool = false

    private var targetFolderName: String {
        guard let fid = rule.folderId, !fid.isEmpty else {
            return TroveL10n.t("ingest.folder.uncat", fallback: "未分类")
        }
        return appState.flatFolders.first(where: { $0.id == fid })?.name
            ?? TroveL10n.t("ingest.folder.selected", fallback: "已选文件夹")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Toggle("", isOn: Binding(
                    get: { rule.enabled },
                    set: { next in
                        var updated = rule
                        updated.enabled = next
                        ingest.updateWatchRule(updated)
                    }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.mini)

                Image(systemName: isDirectoryUnavailable ? "folder.badge.questionmark" : "folder.fill")
                    .font(.caption)
                    .foregroundStyle(isDirectoryUnavailable ? Color.orange : (rule.enabled && ingest.watchEnabled ? Color.accentColor : Color.secondary))

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(rule.displayName).font(.callout.weight(.medium)).lineLimit(1)
                        if isDirectoryUnavailable {
                            AIStatusBadge(TroveL10n.t("ingest.watch.folder_missing", fallback: "目录不可用"), style: .warning)
                        }
                    }
                    Text(TroveSettingsHelpers.abbreviatedPath(rule.dir))
                        .font(.caption2.monospaced())
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .help(rule.dir)

                Spacer(minLength: 6)

                if isDirectoryUnavailable {
                    Button(TroveL10n.t("ingest.watch.relocate", fallback: "重新定位…")) {
                        relocateWatchDirectory()
                    }
                    .controlSize(.mini)
                } else {
                    Button {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: rule.dir)])
                    } label: {
                        Image(systemName: "arrow.up.forward.square").font(.caption)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(TroveL10n.t("action.reveal_finder", fallback: "在 Finder 中显示"))
                    .help(TroveL10n.t("action.reveal_finder", fallback: "在 Finder 中显示"))
                }

                Button {
                    _ = ingest.scanWatchFoldersNow()
                } label: {
                    Image(systemName: "arrow.clockwise").font(.caption)
                }
                .buttonStyle(.borderless)
                .disabled(isDirectoryUnavailable || !ingest.watchEnabled || !rule.enabled || ingest.isScanningWatch || !appState.isWritable)
                .accessibilityLabel(TroveL10n.t("ingest.ui.s2.rule.scan_a11y", fallback: "立即扫描监控文件夹"))
                .help(appState.isWritable ? TroveL10n.t("ingest.ui.s2.rule.scan_help", fallback: "立即扫描监控文件夹") : appState.readOnlyReasonMessage)

                Button(role: .destructive) {
                    showDeleteConfirm = true
                } label: {
                    Image(systemName: "trash").font(.caption).foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(TroveL10n.t("ingest.rule.del_help", fallback: "删除此监控规则"))
                .help(TroveL10n.t("ingest.rule.del_help", fallback: "删除此监控规则"))
            }

            HStack(spacing: 8) {
                Picker("", selection: Binding(
                    get: { rule.mode },
                    set: { next in
                        guard next != rule.mode else { return }
                        if next == .move {
                            showMoveModeConfirm = true
                        } else {
                            var updated = rule
                            updated.mode = next
                            ingest.updateWatchRule(updated)
                        }
                    }
                )) {
                    ForEach(WatchImportMode.allCases) { m in Text(m.label).tag(m) }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .controlSize(.small)
                .frame(width: 112)

                SearchableFolderPicker(
                    folders: appState.writableFolders,
                    checkedFolderIds: rule.folderId.map { [$0] },
                    noneOptionTitle: TroveL10n.t("ingest.folder.uncat", fallback: "未分类"),
                    isNoneSelected: rule.folderId == nil,
                    onSelectNone: {
                        var updated = rule
                        updated.folderId = nil
                        ingest.updateWatchRule(updated)
                    },
                    arrowEdge: .bottom
                ) { folder in
                    var updated = rule
                    updated.folderId = folder.id
                    ingest.updateWatchRule(updated)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: rule.folderId == nil ? "tray" : "folder").font(.caption2)
                        Text(targetFolderName).font(.caption).lineLimit(1)
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Toggle(TroveL10n.t("ingest.rule.keep_subdirs", fallback: "保留子目录"), isOn: Binding(
                    get: { rule.preserveSubdirs },
                    set: { next in
                        var updated = rule
                        updated.preserveSubdirs = next
                        ingest.updateWatchRule(updated)
                    }
                ))
                .toggleStyle(.checkbox)
                .controlSize(.small)

                TextField(TroveL10n.t("ingest.rule.auto_tags", fallback: "自动标签"), text: $tagsDraft)
                    .font(.caption)
                    .frame(minWidth: 84, maxWidth: .infinity)
                    .onSubmit { commitRuleTagsImmediately() }
                    .troveOnChange(of: tagsDraft) { _, newVal in
                        tagCommitTask?.cancel()
                        let parsed = TroveFormat.parseTags(newVal)
                        guard parsed != rule.autoTags else { return }
                        let ruleId = rule.id
                        tagCommitTask = Task { @MainActor in
                            try? await Task.sleep(nanoseconds: 400_000_000)
                            guard !Task.isCancelled else { return }
                            commitRuleTags(parsed, ruleId: ruleId)
                        }
                    }
            }
            .padding(.leading, 30)
        }
        .padding(.vertical, 4)
        .opacity(ingest.watchEnabled ? (rule.enabled ? 1.0 : 0.65) : 0.55)
        .onAppear { tagsDraft = rule.autoTags.joined(separator: ", ") }
        .troveOnChange(of: rule.autoTags) { _, next in
            if TroveFormat.parseTags(tagsDraft) != next {
                tagsDraft = next.joined(separator: ", ")
            }
        }
        .onDisappear {
            tagCommitTask?.cancel()
            tagCommitTask = nil
            let parsed = TroveFormat.parseTags(tagsDraft)
            if parsed != rule.autoTags { commitRuleTags(parsed, ruleId: rule.id) }
        }
        .alert(TroveL10n.t("ingest.rule.move_title", fallback: "切换为「移动入库」模式？"), isPresented: $showMoveModeConfirm) {
            Button(TroveL10n.t("ingest.rule.move_confirm", fallback: "确认移动入库"), role: .destructive) {
                if var latest = ingest.watchRules.first(where: { $0.id == rule.id }) {
                    latest.mode = .move
                    ingest.updateWatchRule(latest)
                }
            }
            Button(TroveL10n.t("common.cancel", fallback: "取消"), role: .cancel) {}
        } message: {
            Text(TroveL10n.f("ingest.rule.move_msg", fallback: "「移动入库」会在素材导入后移除原目录「%@」中的源文件。", rule.displayName))
        }
        .alert(TroveL10n.f("ingest.rule.del_title", fallback: "删除监控规则「%@」？", rule.displayName), isPresented: $showDeleteConfirm) {
            Button(TroveL10n.t("ingest.rule.del_confirm", fallback: "删除规则"), role: .destructive) {
                tagCommitTask?.cancel()
                tagCommitTask = nil
                ingest.removeWatchRule(id: rule.id)
            }
            Button(TroveL10n.t("common.cancel", fallback: "取消"), role: .cancel) {}
        } message: {
            Text(TroveL10n.t("ingest.rule.del_msg", fallback: "仅删除此监控规则，不会删除文件夹中原文件或已导入的素材。"))
        }
    }

    private func commitRuleTagsImmediately() {
        tagCommitTask?.cancel()
        tagCommitTask = nil
        commitRuleTags(TroveFormat.parseTags(tagsDraft), ruleId: rule.id)
    }

    private func commitRuleTags(_ parsed: [String], ruleId: String) {
        guard var latest = ingest.watchRules.first(where: { $0.id == ruleId }) else { return }
        guard latest.autoTags != parsed else { return }
        latest.autoTags = parsed
        ingest.updateWatchRule(latest)
    }

    private func relocateWatchDirectory() {
        let panel = NSOpenPanel()
        panel.title = TroveL10n.t("ingest.watch.relocate_title", fallback: "重新定位监控文件夹")
        panel.prompt = TroveL10n.t("ingest.watch.relocate_prompt", fallback: "选择")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        var updated = rule
        updated.dir = url.standardizedFileURL.path
        ingest.updateWatchRule(updated)
    }
}
