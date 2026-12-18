import AppKit
import Foundation
import SwiftUI

// MARK: - Shared MCP Settings Controller (Deduplicates Settings Pane & AI Studio Card)

@MainActor
final class MCPSettingsController: ObservableObject {
    static let shared = MCPSettingsController()

    @Published var selectedClient: MCPClientKind = .claudeDesktop
    @Published var writePolicy: MCPWritePolicy
    @Published var ocapProposeOnly: Bool
    @Published var toolset: MCPToolset
    @Published var allowRoots: [String]
    @Published var copiedCommandFeedback: Bool = false
    @Published var copiedJSONFeedback: Bool = false
    @Published var lastActionMessage: String? = nil
    @Published var lastActionIsError: Bool = false
    @Published var lastActionFileURL: URL? = nil
    @Published var isTestingEntrypoint: Bool = false
    @Published var lastTestResult: MCPEntrypointTestResult? = nil
    @Published var configRevision: Int = 0

    // Cached off-main probe results (never run synchronous FileManager/Data/JSONSerialization in SwiftUI body)
    @Published private(set) var targetConfigExistsCache: Bool = false
    @Published private(set) var hasTroveEntryCache: Bool = false
    @Published private(set) var revealableConfigURLCache: URL? = nil
    @Published private(set) var configuredClientsCache: [MCPClientKind] = []
    @Published private(set) var outdatedClientsCache: [MCPClientKind] = []

    private var cachedExecResolution: MCPExecutablePathResolution? = nil
    private var lastProbedLibraryPath: String? = nil
    private var probeTask: Task<Void, Never>? = nil

    private init() {
        self.writePolicy = MCPConfigManager.loadWritePolicy()
        self.ocapProposeOnly = MCPConfigManager.loadOcapProposeOnly()
        self.toolset = MCPConfigManager.loadToolset()
        self.allowRoots = MCPConfigManager.loadAllowRoots()
        refreshClientConfigProbe()
    }

    func setWritePolicy(_ policy: MCPWritePolicy, shouldPersist: Bool) {
        guard writePolicy != policy else { return }
        writePolicy = policy
        if shouldPersist {
            MCPConfigManager.saveWritePolicy(policy)
        }
        refreshClientConfigProbe()
    }

    func setOcapProposeOnly(_ enabled: Bool, shouldPersist: Bool, libHandle: TroveLibraryHandle? = nil) {
        guard ocapProposeOnly != enabled else { return }
        ocapProposeOnly = enabled
        if shouldPersist {
            MCPConfigManager.saveOcapProposeOnly(enabled)
        }
        if let lib = libHandle {
            let mode = enabled ? "propose_only" : "direct"
            Task.detached(priority: .utility) {
                _ = lib.workflowMutate(
                    op: "ocap.set_default_write_mode",
                    payload: ["writeMode": mode]
                )
            }
        }
        refreshClientConfigProbe()
    }

    func setToolset(_ nextToolset: MCPToolset, shouldPersist: Bool) {
        guard toolset != nextToolset else { return }
        toolset = nextToolset
        if shouldPersist {
            MCPConfigManager.saveToolset(nextToolset)
        }
        refreshClientConfigProbe()
    }

    @discardableResult
    func addAllowRoot(
        _ rawPath: String,
        currentLibraryPath: String?,
        shouldPersist: Bool,
        appState: AppState? = nil
    ) -> Result<String, MCPAllowRootValidationError> {
        let validation = MCPConfigManager.validateAllowRootPath(
            rawPath,
            currentLibraryPath: currentLibraryPath,
            existingRoots: allowRoots
        )
        switch validation {
        case .success(let normalized):
            allowRoots.append(normalized)
            if shouldPersist {
                MCPConfigManager.saveAllowRoots(allowRoots)
            }
            refreshClientConfigProbe()
            appState?.showToast(
                TroveL10n.f("mcp.roots.toast.added", fallback: "已添加 --allow-root 白名单目录：%@", URL(fileURLWithPath: normalized).lastPathComponent),
                severity: .success
            )
            return .success(normalized)
        case .failure(let err):
            appState?.showToast(err.localizedDescription, severity: .warning)
            return .failure(err)
        }
    }

    func removeAllowRoot(_ path: String, shouldPersist: Bool) {
        allowRoots.removeAll { $0 == path }
        if shouldPersist {
            MCPConfigManager.saveAllowRoots(allowRoots)
        }
        refreshClientConfigProbe()
    }

    func promptAddAllowRootPanel(appState: AppState) {
        let panel = NSOpenPanel()
        panel.title = TroveL10n.t("mcp.roots.panel.title", fallback: "选取受控交付与回流目录（--allow-root）")
        panel.message = TroveL10n.t("mcp.roots.panel.msg", fallback: "仅授权特定工作目录供 MCP export_to_root / import_from_root 使用，严禁选取系统目录或当前资源库内部。")
        panel.prompt = TroveL10n.t("mcp.roots.panel.prompt", fallback: "加入白名单")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true

        guard panel.runModal() == .OK, let url = panel.url else { return }
        _ = addAllowRoot(
            url.path,
            currentLibraryPath: appState.libraryPath.isEmpty ? nil : appState.libraryPath,
            shouldPersist: appState.shouldPersistUserPreferences,
            appState: appState
        )
    }

    func selectClient(_ client: MCPClientKind) {
        guard selectedClient != client else { return }
        selectedClient = client
        lastActionMessage = nil
        lastActionFileURL = nil
        refreshClientConfigProbe()
    }

    func executableResolution() -> MCPExecutablePathResolution {
        if let cached = cachedExecResolution {
            return cached
        }
        let resolved = MCPConfigManager.inspectExecutablePath()
        cachedExecResolution = resolved
        return resolved
    }

    func entrypointCommand(libraryPath: String?) -> String {
        MCPConfigManager.entrypointCommandString(
            executablePath: executableResolution().effectivePath,
            libraryPath: libraryPath,
            policy: writePolicy,
            toolset: toolset,
            allowRoots: allowRoots
        )
    }

    func previewJSON(libraryPath: String?) -> String {
        MCPConfigManager.snippetJSONString(
            for: selectedClient,
            executablePath: executableResolution().effectivePath,
            libraryPath: libraryPath,
            policy: writePolicy,
            toolset: toolset,
            allowRoots: allowRoots,
            ocapProposeOnly: ocapProposeOnly
        )
    }

    /// Asynchronously probes the selected client's config file existence, `mcpServers.trove` entry,
    /// and policy drift against currently selected settings off-main.
    func refreshClientConfigProbe() {
        refreshClientConfigProbe(libraryPath: lastProbedLibraryPath)
    }

    func refreshClientConfigProbe(libraryPath: String?) {
        lastProbedLibraryPath = libraryPath
        probeTask?.cancel()
        let client = selectedClient
        let writtenURL = lastActionFileURL
        let expectedRev = configRevision
        let policy = writePolicy
        let proposeOnly = ocapProposeOnly
        let currentToolset = toolset
        let currentRoots = allowRoots
        let execPath = executableResolution().effectivePath

        probeTask = Task.detached(priority: .utility) { [weak self] in
            let defaultURL = client.defaultConfigURL
            let exists = FileManager.default.fileExists(atPath: defaultURL.path)
            let hasEntry = exists ? MCPConfigManager.hasTroveServerEntry(client: client) : false
            let revealable: URL? = {
                if let writtenURL, FileManager.default.fileExists(atPath: writtenURL.path) {
                    return writtenURL
                }
                return exists ? defaultURL : nil
            }()
            let configuredAll = MCPClientKind.allCases.filter {
                MCPConfigManager.hasTroveServerEntry(client: $0)
            }
            let outdatedAll = configuredAll.filter {
                !MCPConfigManager.clientConfigMatchesExpected(
                    client: $0,
                    executablePath: execPath,
                    libraryPath: libraryPath,
                    policy: policy,
                    toolset: currentToolset,
                    allowRoots: currentRoots,
                    ocapProposeOnly: proposeOnly
                )
            }
            if Task.isCancelled { return }
            await MainActor.run { [weak self] in
                guard let self,
                      !Task.isCancelled,
                      self.selectedClient == client,
                      self.configRevision == expectedRev,
                      self.writePolicy == policy,
                      self.ocapProposeOnly == proposeOnly,
                      self.toolset == currentToolset,
                      self.allowRoots == currentRoots
                else { return }
                if self.targetConfigExistsCache != exists {
                    self.targetConfigExistsCache = exists
                }
                if self.hasTroveEntryCache != hasEntry {
                    self.hasTroveEntryCache = hasEntry
                }
                if self.revealableConfigURLCache != revealable {
                    self.revealableConfigURLCache = revealable
                }
                if self.configuredClientsCache != configuredAll {
                    self.configuredClientsCache = configuredAll
                }
                if self.outdatedClientsCache != outdatedAll {
                    self.outdatedClientsCache = outdatedAll
                }
            }
        }
    }

    func targetConfigExists(for client: MCPClientKind) -> Bool {
        if client == selectedClient {
            return targetConfigExistsCache
        }
        return false
    }

    func hasTroveEntry(for client: MCPClientKind) -> Bool {
        if client == selectedClient {
            return hasTroveEntryCache
        }
        return false
    }

    func revealableConfigURL(for client: MCPClientKind) -> URL? {
        if client == selectedClient {
            return revealableConfigURLCache
        }
        return nil
    }

    func copyEntrypointCommand(appState: AppState) {
        let libPath = appState.libraryPath.isEmpty ? nil : appState.libraryPath
        let cmd = entrypointCommand(libraryPath: libPath)
        TrovePasteboard.copy(cmd)
        copiedCommandFeedback = true
        appState.showToast(TroveL10n.t("mcp.toast.copied_cmd", fallback: "已复制 MCP 原地入口命令"))
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            self.copiedCommandFeedback = false
        }
    }

    func copyPreviewJSON(appState: AppState, libraryPath: String?) {
        TrovePasteboard.copy(previewJSON(libraryPath: libraryPath))
        copiedJSONFeedback = true
        if selectedClient.configFormat == .toml {
            appState.showToast(TroveL10n.f(
                "mcp.toast.copied_toml",
                fallback: "已复制 %@ MCP TOML 配置",
                selectedClient.displayName
            ))
        } else {
            appState.showToast(TroveL10n.f(
                "mcp.toast.copied_json",
                fallback: "已复制 %@ MCP JSON 配置",
                selectedClient.displayName
            ))
        }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            self.copiedJSONFeedback = false
        }
    }

    func writeSelectedClientConfig(appState: AppState, libraryPath: String?) {
        let client = selectedClient
        let policy = writePolicy
        let proposeOnly = ocapProposeOnly
        let currentToolset = toolset
        let currentRoots = allowRoots
        let effectiveExecPath = executableResolution().effectivePath
        Task.detached(priority: .userInitiated) {
            let result = MCPConfigManager.writeClientConfig(
                client: client,
                executablePath: effectiveExecPath,
                libraryPath: libraryPath,
                policy: policy,
                toolset: currentToolset,
                allowRoots: currentRoots,
                ocapProposeOnly: proposeOnly
            )
            await MainActor.run {
                self.configRevision &+= 1
                switch result {
                case .success(let info):
                    self.lastActionIsError = false
                    self.lastActionFileURL = info.configURL
                    var parts: [String] = []
                    parts.append(TroveL10n.f(
                        "mcp.toast.written",
                        fallback: "已安全写入 %@ 配置（%@）",
                        client.displayName,
                        policy.shortLabel
                    ))
                    if !info.preservedOtherServers.isEmpty {
                        parts.append(TroveL10n.f(
                            "mcp.toast.preserved_full",
                            fallback: "完整保留其余 %d 个 MCP Server",
                            info.preservedOtherServers.count
                        ))
                    }
                    if let bak = info.backupURL {
                        parts.append(TroveL10n.f("mcp.toast.backed_up", fallback: "已备份至 %@", bak.lastPathComponent))
                    }
                    let summary = parts.joined(separator: " · ")
                    self.lastActionMessage = summary
                    appState.showToast(summary)
                case .failure(let err):
                    self.lastActionIsError = true
                    self.lastActionFileURL = nil
                    self.lastActionMessage = err.localizedDescription
                    appState.showToast(err.localizedDescription)
                }
                self.refreshClientConfigProbe(libraryPath: libraryPath)
            }
        }
    }

    func syncAllConfiguredClients(appState: AppState, libraryPath: String?) {
        let targets = configuredClientsCache
        guard !targets.isEmpty else { return }
        let policy = writePolicy
        let proposeOnly = ocapProposeOnly
        let currentToolset = toolset
        let currentRoots = allowRoots
        let effectiveExecPath = executableResolution().effectivePath
        Task.detached(priority: .userInitiated) {
            var updated: [String] = []
            var failed: [String] = []
            for client in targets {
                let res = MCPConfigManager.writeClientConfig(
                    client: client,
                    executablePath: effectiveExecPath,
                    libraryPath: libraryPath,
                    policy: policy,
                    toolset: currentToolset,
                    allowRoots: currentRoots,
                    ocapProposeOnly: proposeOnly
                )
                switch res {
                case .success:
                    updated.append(client.displayName)
                case .failure:
                    failed.append(client.displayName)
                }
            }
            let finalUpdated = updated
            let finalFailed = failed
            await MainActor.run {
                self.configRevision &+= 1
                if finalFailed.isEmpty {
                    let msg = TroveL10n.f(
                        "mcp.toast.synced_all_ok",
                        fallback: "已同步更新 %d 个已配置的 AI 客户端（%@）",
                        finalUpdated.count,
                        finalUpdated.joined(separator: "、")
                    )
                    self.lastActionIsError = false
                    self.lastActionMessage = msg
                    appState.showToast(msg, severity: .success)
                } else {
                    let msg = TroveL10n.f(
                        "mcp.toast.synced_all_partial",
                        fallback: "已更新 %d 个客户端，%d 个失败（%@）",
                        finalUpdated.count,
                        finalFailed.count,
                        finalFailed.joined(separator: "、")
                    )
                    self.lastActionIsError = true
                    self.lastActionMessage = msg
                    appState.showToast(msg, severity: .warning)
                }
                self.refreshClientConfigProbe(libraryPath: libraryPath)
            }
        }
    }

    func removeSelectedClientConfig(appState: AppState) {
        let client = selectedClient
        Task.detached(priority: .userInitiated) {
            let result = MCPConfigManager.removeClientConfig(client: client)
            let existsAfter: Bool
            if case .success(let info) = result {
                existsAfter = FileManager.default.fileExists(atPath: info.configURL.path)
            } else {
                existsAfter = false
            }
            await MainActor.run {
                self.configRevision &+= 1
                switch result {
                case .success(let info):
                    self.lastActionIsError = false
                    self.lastActionFileURL = existsAfter ? info.configURL : nil
                    let summary: String
                    if info.removed {
                        var parts = [TroveL10n.f(
                            "mcp.toast.removed",
                            fallback: "已从 %@ 移除 Trove MCP 配置",
                            client.displayName
                        )]
                        if !info.preservedOtherServers.isEmpty {
                            parts.append(TroveL10n.f(
                                "mcp.toast.preserved",
                                fallback: "保留其余 %d 个 MCP Server",
                                info.preservedOtherServers.count
                            ))
                        }
                        if let bak = info.backupURL {
                            parts.append(TroveL10n.f("mcp.toast.backed_up", fallback: "已备份至 %@", bak.lastPathComponent))
                        }
                        summary = parts.joined(separator: " · ")
                    } else {
                        summary = TroveL10n.f(
                            "mcp.toast.not_found",
                            fallback: "%@ 配置中当前未包含 trove 条目",
                            client.displayName
                        )
                    }
                    self.lastActionMessage = summary
                    appState.showToast(summary)
                case .failure(let err):
                    self.lastActionIsError = true
                    self.lastActionMessage = err.localizedDescription
                    appState.showToast(err.localizedDescription)
                }
                self.refreshClientConfigProbe()
            }
        }
    }

    func testEntrypoint(appState: AppState, libraryPath: String?) {
        guard !isTestingEntrypoint else { return }
        isTestingEntrypoint = true
        lastTestResult = nil
        let execPath = executableResolution().effectivePath
        let policy = writePolicy
        let currentToolset = toolset
        let currentRoots = allowRoots
        Task { @MainActor in
            let result = await MCPConfigManager.testEntrypoint(
                executablePath: execPath,
                libraryPath: libraryPath,
                policy: policy,
                toolset: currentToolset,
                allowRoots: currentRoots
            )
            self.isTestingEntrypoint = false
            self.lastTestResult = result
            appState.showToast(result.message, severity: result.ok ? .info : .warning)
        }
    }
}
