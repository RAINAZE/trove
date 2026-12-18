import Foundation

// MARK: - Privacy Firewall & MCP Client Configuration Models

struct PrivacyFirewallStats: Equatable, Sendable {
    let mcpHiddenFolderCount: Int
    let aiBlockedFolderCount: Int
    let mcpHiddenAssetCount: Int
    let aiBlockedAssetCount: Int
    let totalAliveAssets: Int

    static let empty = PrivacyFirewallStats(
        mcpHiddenFolderCount: 0,
        aiBlockedFolderCount: 0,
        mcpHiddenAssetCount: 0,
        aiBlockedAssetCount: 0,
        totalAliveAssets: 0
    )

    var hasAnyRestriction: Bool {
        mcpHiddenFolderCount > 0 || aiBlockedFolderCount > 0 || mcpHiddenAssetCount > 0 || aiBlockedAssetCount > 0
    }
}

enum MCPWritePolicy: String, CaseIterable, Identifiable, Codable, Sendable {
    case readOnly = "read_only"
    case allowWrite = "allow_write"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .readOnly:
            return TroveL10n.t("model.mcp.readonly_full", fallback: "只读安全模式")
        case .allowWrite:
            return TroveL10n.t("model.mcp.allow_write_full", fallback: "允许写入（默认 dry_run 预览 + 可撤销）")
        }
    }

    var shortLabel: String {
        switch self {
        case .readOnly: return TroveL10n.t("model.mcp.readonly_short", fallback: "只读安全")
        case .allowWrite: return TroveL10n.t("model.mcp.allow_write_short", fallback: "允许写入")
        }
    }

    var allowsWrite: Bool {
        self == .allowWrite
    }

    var detailDescription: String {
        switch self {
        case .readOnly:
            return TroveL10n.t("model.mcp.readonly_desc", fallback: "AI 客户端仅可检索、阅读元数据/OCR/人物/色彩/语义，彻底禁止任何修改或删除。")
        case .allowWrite:
            return TroveL10n.t("model.mcp.allow_write_desc", fallback: "开放受控写工具（含 item_update / 批注 / 标签 / 文件夹归档），默认 dry_run 预览并支持 SQLite 真撤销。")
        }
    }
}

enum MCPConfigFormat: String, Sendable {
    case json
    case toml
}

enum MCPClientKind: String, CaseIterable, Identifiable, Sendable {
    case claudeDesktop
    case cursor
    case vsCode
    case windsurf
    case claudeCode
    case codexCLI
    case antigravity
    case raycast

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .claudeDesktop: return "Claude Desktop"
        case .cursor: return "Cursor"
        case .vsCode: return "VS Code"
        case .windsurf: return "Windsurf"
        case .claudeCode: return "Claude Code"
        case .codexCLI: return "Codex CLI"
        case .antigravity: return "Antigravity"
        case .raycast: return "Raycast"
        }
    }

    var sfSymbol: String {
        switch self {
        case .claudeDesktop: return "sparkles.rectangle.stack"
        case .cursor: return "cursorarrow.rays"
        case .vsCode: return "chevron.left.forwardslash.chevron.right"
        case .windsurf: return "wind"
        case .claudeCode: return "terminal"
        case .codexCLI: return "terminal.fill"
        case .antigravity: return "cpu"
        case .raycast: return "bolt.circle"
        }
    }

    var configFormat: MCPConfigFormat {
        switch self {
        case .codexCLI:
            return .toml
        case .claudeDesktop, .cursor, .vsCode, .windsurf, .claudeCode, .antigravity, .raycast:
            return .json
        }
    }

    var jsonServersRootKey: String {
        switch self {
        case .vsCode:
            return "servers"
        case .claudeDesktop, .cursor, .windsurf, .claudeCode, .codexCLI, .antigravity, .raycast:
            return "mcpServers"
        }
    }

    var includesStdioTypeField: Bool {
        self == .vsCode
    }

    var defaultConfigURL: URL {
        let home = FileManager.default.homeDirectoryForCurrentUser
        switch self {
        case .claudeDesktop:
            return home
                .appendingPathComponent("Library/Application Support/Claude/claude_desktop_config.json")
        case .cursor:
            return home
                .appendingPathComponent(".cursor/mcp.json")
        case .vsCode:
            return home
                .appendingPathComponent("Library/Application Support/Code/User/mcp.json")
        case .windsurf:
            return home
                .appendingPathComponent(".codeium/windsurf/mcp_config.json")
        case .claudeCode:
            return home
                .appendingPathComponent(".claude.json")
        case .codexCLI:
            return home
                .appendingPathComponent(".codex/config.toml")
        case .antigravity:
            return home
                .appendingPathComponent(".gemini/antigravity/mcp_config.json")
        case .raycast:
            return home
                .appendingPathComponent("Library/Application Support/com.raycast.macos/mcp-config.json")
        }
    }

    var displayConfigPath: String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let full = defaultConfigURL.path
        if full.hasPrefix(home) {
            return "~" + full.dropFirst(home.count)
        }
        return full
    }

    var usageNote: String {
        switch self {
        case .claudeDesktop:
            return TroveL10n.t("model.mcp.note.claude_desktop", fallback: "写入后重启 Claude Desktop 即可在工具栏看到 Trove MCP 2.0 工具集。")
        case .cursor:
            return TroveL10n.t("model.mcp.note.cursor", fallback: "写入全局 ~/.cursor/mcp.json，重启或在 Cursor Settings → MCP 中刷新即可生效。")
        case .vsCode:
            return TroveL10n.t("models.s2.mcp.note.vscode", fallback: "写入 VS Code 用户级 mcp.json（使用 servers 根节点与 type: stdio），重启或重载窗口即可在 Copilot Chat 中启用 Trove MCP 工具集。")
        case .windsurf:
            return TroveL10n.t("models.s2.mcp.note.windsurf", fallback: "写入全局 ~/.codeium/windsurf/mcp_config.json 的 mcpServers，重启 Windsurf 或在 Cascade MCP 面板刷新即可生效。")
        case .claudeCode:
            return TroveL10n.t("model.mcp.note.claude_code", fallback: "写入用户级 ~/.claude.json 的 mcpServers（保留所有已有项目与 MCP 配置，且永不覆盖首次生成的原始 .bak 备份）。")
        case .codexCLI:
            return TroveL10n.t("models.s2.mcp.note.codex", fallback: "写入 ~/.codex/config.toml 的 [mcp_servers.trove] 配置段（保留其余配置并生成 .bak 备份），也可直接复制下方 TOML 片段或入口命令。")
        case .antigravity:
            return TroveL10n.t("model.mcp.note.antigravity", fallback: "写入 ~/.gemini/antigravity/mcp_config.json 的 mcpServers，重启或刷新 MCP 服务列表即可生效。")
        case .raycast:
            return TroveL10n.t("model.mcp.note.raycast", fallback: "写入 Raycast MCP 配置并支持一键复制 JSON，也可在 Raycast「Install Server」中直接粘贴导入。")
        }
    }
}

enum MCPExecutablePathWarningKind: Equatable, Sendable {
    case appTranslocation
    case mountedVolume
    case downloadsFolder
}

struct MCPExecutablePathResolution: Equatable, Sendable {
    let effectivePath: String
    let runningBundlePath: String
    let warningKind: MCPExecutablePathWarningKind?
    let substitutedInstalledApp: Bool

    var isFragileRunningLocation: Bool {
        warningKind != nil
    }

    var warningMessage: String? {
        guard let warningKind else { return nil }
        let reason: String
        switch warningKind {
        case .appTranslocation:
            reason = TroveL10n.t("model.mcp.warn.translocation", fallback: "当前正从系统临时隔离路径（App Translocation）运行")
        case .mountedVolume:
            reason = TroveL10n.t("model.mcp.warn.volume", fallback: "当前正从挂载的磁盘映像或外置卷（/Volumes/…）运行")
        case .downloadsFolder:
            reason = TroveL10n.t("model.mcp.warn.downloads", fallback: "当前正从「下载」文件夹（~/Downloads/）直接运行")
        }
        if substitutedInstalledApp {
            return TroveL10n.f("model.mcp.warn.substituted", fallback: "%@。已自动优先使用 /Applications 中已安装的稳定入口（%@）；建议始终从「应用程序」启动 Trove。", reason, effectivePath)
        }
        return TroveL10n.f("model.mcp.warn.move_app", fallback: "%@，直接写入配置会在卸载镜像或重启后失效。请先将 Trove 移至「应用程序（/Applications）」并重新打开，再执行写入。", reason)
    }
}

struct MCPConfigRemoveResult: Equatable, Sendable {
    let configURL: URL
    let backupURL: URL?
    let removed: Bool
    let preservedOtherServers: [String]
}

struct MCPEntrypointTestResult: Equatable, Sendable {
    let ok: Bool
    let serverName: String?
    let serverVersion: String?
    let toolCount: Int
    let elapsedMs: Int
    let message: String
    let isPermissionDeniedHint: Bool
}

enum MCPConfigBackupPolicy {
    /// Returns a non-destructive backup URL next to `targetURL`.
    /// Preserves the original `<file>.bak` forever once created, generating timestamped
    /// `<file>.<yyyyMMdd-HHmmss>.bak` backups on subsequent modifications.
    static func nextBackupURL(for targetURL: URL, now: Date = Date()) -> URL {
        let fm = FileManager.default
        let baseBak = URL(fileURLWithPath: targetURL.path + ".bak")
        if !fm.fileExists(atPath: baseBak.path) {
            return baseBak
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = formatter.string(from: now)
        var candidate = URL(fileURLWithPath: "\(targetURL.path).\(stamp).bak")
        var seq = 2
        while fm.fileExists(atPath: candidate.path) {
            candidate = URL(fileURLWithPath: "\(targetURL.path).\(stamp)-\(seq).bak")
            seq += 1
        }
        return candidate
    }
}
