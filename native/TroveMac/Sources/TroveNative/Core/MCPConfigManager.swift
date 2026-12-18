import AppKit
import Foundation
import SwiftUI

// MARK: - MCP Client Configuration Builder, Entrypoint Tester & Safe JSON Merger (.bak Backup)

struct MCPConfigWriteResult: Equatable, Sendable {
    let configURL: URL
    let backupURL: URL?
    let preservedOtherServers: [String]
    let createdNewFile: Bool
}

enum MCPConfigWriteError: LocalizedError, Equatable, Sendable {
    case invalidExistingJSON(String)
    case invalidServersObject(String)
    case backupFailed(String)
    case writeFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidExistingJSON(let detail):
            return TroveL10n.f(
                "mcp.err.invalid_json",
                fallback: "现有配置文件不是合法 JSON 对象，已中止写入以防损坏其他配置（%@）",
                detail
            )
        case .invalidServersObject(let detail):
            return TroveL10n.f(
                "mcp.err.invalid_servers",
                fallback: "现有配置文件中的 mcpServers 字段格式异常，已中止写入（%@）",
                detail
            )
        case .backupFailed(let detail):
            return TroveL10n.f(
                "mcp.err.backup_failed",
                fallback: "创建备份文件失败，已中止写入（%@）",
                detail
            )
        case .writeFailed(let detail):
            return TroveL10n.f(
                "mcp.err.write_failed",
                fallback: "写入 MCP 配置文件失败（%@）",
                detail
            )
        }
    }
}

private final class MCPProcessDataBox: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func set(_ value: Data) {
        lock.withLock { data = value }
    }

    func get() -> Data {
        lock.withLock { data }
    }
}

private final class MCPProcessFlagBox: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false

    func set(_ value: Bool) {
        lock.withLock { flag = value }
    }

    func get() -> Bool {
        lock.withLock { flag }
    }
}

private final class MCPProcessRefBox: @unchecked Sendable {
    let process: Process
    init(_ process: Process) {
        self.process = process
    }
}

// MARK: - MCP 3.0 Toolset & Controlled `--allow-root` Allowlist Types

enum MCPToolset: String, CaseIterable, Identifiable, Codable, Sendable {
    case core = "core"
    case curate = "curate"
    case full = "full"

    var id: String { rawValue }

    var shortLabel: String {
        switch self {
        case .core: return TroveL10n.t("mcp.toolset.core_short", fallback: "核心检索")
        case .curate: return TroveL10n.t("mcp.toolset.curate_short", fallback: "日常整理")
        case .full: return TroveL10n.t("mcp.toolset.full_short", fallback: "完整工具")
        }
    }

    var detailDescription: String {
        switch self {
        case .core:
            return TroveL10n.t("mcp.toolset.core_desc", fallback: "精简核心检索与详情工具，显著降低外部 AI 代理上下文占用。")
        case .curate:
            return TroveL10n.t("mcp.toolset.curate_desc", fallback: "开放检索、标签、文件夹、叠放与审片工具，适合日常整理。")
        case .full:
            return TroveL10n.t("mcp.toolset.full_desc", fallback: "默认完整 MCP 3.0 工具集（含 4×4 拼板、多库切换、情绪板与受控导出/采集）。")
        }
    }
}

enum MCPAllowRootValidationError: LocalizedError, Equatable, Sendable {
    case emptyPath
    case notDirectory
    case forbiddenSystemDirectory
    case insideActiveLibrary
    case duplicatePath

    var errorDescription: String? {
        switch self {
        case .emptyPath:
            return TroveL10n.t("mcp.roots.err.empty", fallback: "请选取有效的本地文件夹")
        case .notDirectory:
            return TroveL10n.t("mcp.roots.err.not_dir", fallback: "所选路径不存在或不是普通文件夹")
        case .forbiddenSystemDirectory:
            return TroveL10n.t("mcp.roots.err.system_dir", fallback: "禁止将系统目录、根目录或用户主目录整体加入白名单")
        case .insideActiveLibrary:
            return TroveL10n.t("mcp.roots.err.inside_lib", fallback: "禁止将当前资源库包体或其内部目录加入白名单")
        case .duplicatePath:
            return TroveL10n.t("mcp.roots.err.duplicate", fallback: "该目录已在白名单中")
        }
    }
}

enum MCPConfigManager {
    static let writePolicyDefaultsKey = "trove.mcp.writePolicy"
    static let ocapProposeOnlyDefaultsKey = "trove.mcp.ocapProposeOnly"
    static let toolsetDefaultsKey = "trove.mcp.toolset"
    static let allowRootsDefaultsKey = "trove.mcp.allowRoots"

    static let preferredInstalledExecutablePaths: [String] = [
        "/Applications/Trove.app/Contents/MacOS/TroveNative",
    ]

    static var tccTroubleshootingNote: String {
        TroveL10n.t(
            "mcp.note.tcc",
            fallback: "macOS 权限提示（TCC）：若资源库位于「桌面」「文稿」「下载」或外置硬盘且返回 EPERM / 权限被拒，macOS 会将磁盘授权归属至父级 AI 客户端（Claude Desktop / Cursor / Raycast / 终端），请在「系统设置 → 隐私与安全性 → 文件与文件夹 / 完全磁盘访问权限」为对应客户端授权后重试。"
        )
    }

    static var offlineNoLibraryWarning: String {
        TroveL10n.t(
            "mcp.note.no_lib",
            fallback: "当前未打开资源库：生成的配置不含 --lib <路径>，MCP 将依赖运行中 Trove 主程序写入的 ingest-runtime.json 自动发现库路径；如需关闭主程序后真正离线运行，请先打开目标资源库再写入，或手动补充 --lib 参数。"
        )
    }

    static func loadWritePolicy() -> MCPWritePolicy {
        let raw = UserDefaults.standard.string(forKey: writePolicyDefaultsKey) ?? ""
        return MCPWritePolicy(rawValue: raw) ?? .readOnly
    }

    static func saveWritePolicy(_ policy: MCPWritePolicy) {
        UserDefaults.standard.set(policy.rawValue, forKey: writePolicyDefaultsKey)
    }

    /// OCap default write guardrail: defaults to `true` (`propose_only`) so external Agents submit
    /// reviewable proposals instead of mutating the library directly.
    static func loadOcapProposeOnly() -> Bool {
        if UserDefaults.standard.object(forKey: ocapProposeOnlyDefaultsKey) == nil {
            return true
        }
        return UserDefaults.standard.bool(forKey: ocapProposeOnlyDefaultsKey)
    }

    static func saveOcapProposeOnly(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: ocapProposeOnlyDefaultsKey)
    }

    static func loadToolset() -> MCPToolset {
        let raw = UserDefaults.standard.string(forKey: toolsetDefaultsKey) ?? ""
        return MCPToolset(rawValue: raw) ?? .full
    }

    static func saveToolset(_ toolset: MCPToolset) {
        UserDefaults.standard.set(toolset.rawValue, forKey: toolsetDefaultsKey)
    }

    static func loadAllowRoots() -> [String] {
        let raw = UserDefaults.standard.stringArray(forKey: allowRootsDefaultsKey) ?? []
        var out: [String] = []
        var seen = Set<String>()
        for entry in raw {
            let trimmed = entry.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let std = URL(fileURLWithPath: (trimmed as NSString).expandingTildeInPath).standardizedFileURL.path
            if seen.insert(std).inserted {
                out.append(std)
            }
        }
        return out
    }

    static func saveAllowRoots(_ roots: [String]) {
        UserDefaults.standard.set(roots, forKey: allowRootsDefaultsKey)
    }

    static func validateAllowRootPath(
        _ rawPath: String,
        currentLibraryPath: String?,
        existingRoots: [String]
    ) -> Result<String, MCPAllowRootValidationError> {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .failure(.emptyPath) }

        let expanded = (trimmed as NSString).expandingTildeInPath
        let url = URL(fileURLWithPath: expanded).standardizedFileURL
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir),
              isDir.boolValue,
              !ImportPipelineController.isPackageDirectory(url)
        else {
            return .failure(.notDirectory)
        }

        let canon = ImportPipelineController.canonicalNormalizedPath(url)
        let homeCanon = ImportPipelineController.canonicalNormalizedPath(FileManager.default.homeDirectoryForCurrentUser)
        let forbiddenExact: Set<String> = [
            "/", "/System", "/Library", "/Applications", "/Users", "/Volumes",
            "/usr", "/bin", "/sbin", "/etc", "/private", "/private/etc", "/private/var", "/var",
            homeCanon,
        ]
        if forbiddenExact.contains(canon)
            || canon.hasPrefix("/System/")
            || canon.hasPrefix("/Library/")
            || canon.hasPrefix("/usr/")
            || canon.hasPrefix("/bin/")
            || canon.hasPrefix("/sbin/")
            || canon.hasPrefix("/private/etc/")
        {
            return .failure(.forbiddenSystemDirectory)
        }

        let extLower = url.pathExtension.lowercased()
        if extLower == "trovelib" || extLower == "library" {
            return .failure(.insideActiveLibrary)
        }
        if let libPath = currentLibraryPath?.trimmingCharacters(in: .whitespacesAndNewlines), !libPath.isEmpty {
            let libCanon = ImportPipelineController.canonicalNormalizedPath(URL(fileURLWithPath: libPath))
            if canon == libCanon || canon.hasPrefix(libCanon + "/") {
                return .failure(.insideActiveLibrary)
            }
        }

        if existingRoots.contains(where: {
            ImportPipelineController.canonicalNormalizedPath(URL(fileURLWithPath: $0)) == canon
        }) {
            return .failure(.duplicatePath)
        }

        return .success(url.path)
    }

    private static func rawRunningExecutablePath() -> String {
        if let url = Bundle.main.executableURL?.standardizedFileURL, !url.path.isEmpty {
            return url.path
        }
        if let path = Bundle.main.executablePath, !path.isEmpty {
            return path
        }
        if let arg0 = CommandLine.arguments.first, !arg0.isEmpty {
            return URL(fileURLWithPath: arg0).standardizedFileURL.path
        }
        return "/Applications/Trove.app/Contents/MacOS/TroveNative"
    }

    /// Inspects whether the currently running Trove app bundle lives on a fragile/ephemeral path
    /// (mounted DMG `/Volumes/...`, `~/Downloads/`, or macOS Gatekeeper `AppTranslocation`).
    /// When fragile, prefers a stable `/Applications/Trove*.app` executable if installed so
    /// external AI clients never persist an ephemeral path that breaks on unmount or reboot.
    static func inspectExecutablePath(
        bundlePath: String? = nil,
        runningExecutablePath: String? = nil,
        homeDirectory: String? = nil,
        isExecutableCheck: ((String) -> Bool)? = nil
    ) -> MCPExecutablePathResolution {
        let rawBundle = bundlePath ?? Bundle.main.bundleURL.standardizedFileURL.path
        let stdBundle = rawBundle.isEmpty ? "" : URL(fileURLWithPath: rawBundle).standardizedFileURL.path
        let rawExec = runningExecutablePath ?? rawRunningExecutablePath()
        let home = homeDirectory ?? FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
        let downloadsDir = URL(fileURLWithPath: home).appendingPathComponent("Downloads").standardizedFileURL.path
        let checkExec = isExecutableCheck ?? { FileManager.default.isExecutableFile(atPath: $0) }

        let warningKind: MCPExecutablePathWarningKind? = {
            if stdBundle.contains("/AppTranslocation/") || rawExec.contains("/AppTranslocation/") {
                return .appTranslocation
            }
            if stdBundle.hasPrefix("/Volumes/") || rawExec.hasPrefix("/Volumes/") {
                return .mountedVolume
            }
            if stdBundle == downloadsDir
                || stdBundle.hasPrefix(downloadsDir + "/")
                || rawExec.hasPrefix(downloadsDir + "/")
            {
                return .downloadsFolder
            }
            return nil
        }()

        if warningKind != nil {
            for candidate in preferredInstalledExecutablePaths where checkExec(candidate) {
                return MCPExecutablePathResolution(
                    effectivePath: candidate,
                    runningBundlePath: stdBundle,
                    warningKind: warningKind,
                    substitutedInstalledApp: true
                )
            }
        }

        return MCPExecutablePathResolution(
            effectivePath: rawExec,
            runningBundlePath: stdBundle,
            warningKind: warningKind,
            substitutedInstalledApp: false
        )
    }

    static func resolvedExecutablePath() -> String {
        inspectExecutablePath().effectivePath
    }

    static func shellQuote(_ value: String) -> String {
        var escaped = value
        escaped = escaped.replacingOccurrences(of: "\\", with: "\\\\")
        escaped = escaped.replacingOccurrences(of: "\"", with: "\\\"")
        escaped = escaped.replacingOccurrences(of: "$", with: "\\$")
        escaped = escaped.replacingOccurrences(of: "`", with: "\\`")
        return "\"\(escaped)\""
    }

    static func entrypointCommandString(
        executablePath: String,
        libraryPath: String?,
        policy: MCPWritePolicy,
        toolset: MCPToolset = .full,
        allowRoots: [String] = []
    ) -> String {
        var parts: [String] = [shellQuote(executablePath)]
        let args = mcpArguments(
            libraryPath: libraryPath,
            policy: policy,
            toolset: toolset,
            allowRoots: allowRoots
        )
        for arg in args {
            if arg.hasPrefix("--") {
                parts.append(arg)
            } else {
                parts.append(shellQuote(arg))
            }
        }
        return parts.joined(separator: " ")
    }

    static func mcpArguments(
        libraryPath: String?,
        policy: MCPWritePolicy,
        toolset: MCPToolset = .full,
        allowRoots: [String] = []
    ) -> [String] {
        var args: [String] = ["--mcp"]
        if let lib = libraryPath?.trimmingCharacters(in: .whitespacesAndNewlines), !lib.isEmpty {
            args.append(contentsOf: ["--lib", lib])
        }
        if policy.allowsWrite {
            args.append("--allow-write")
        }
        if toolset != .full {
            args.append(contentsOf: ["--toolset", toolset.rawValue])
        }
        var seenRoots = Set<String>()
        for rawRoot in allowRoots {
            let trimmed = rawRoot.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let std = URL(fileURLWithPath: (trimmed as NSString).expandingTildeInPath).standardizedFileURL.path
            if seenRoots.insert(std).inserted {
                args.append(contentsOf: ["--allow-root", std])
            }
        }
        return args
    }

    static func serverEntryObject(
        for client: MCPClientKind = .claudeDesktop,
        executablePath: String,
        libraryPath: String?,
        policy: MCPWritePolicy,
        toolset: MCPToolset = .full,
        allowRoots: [String] = [],
        ocapProposeOnly: Bool = true
    ) -> [String: Any] {
        var entry: [String: Any] = [
            "command": executablePath,
            "args": mcpArguments(
                libraryPath: libraryPath,
                policy: policy,
                toolset: toolset,
                allowRoots: allowRoots
            ),
        ]
        if policy.allowsWrite {
            entry["env"] = [
                "TROVE_MCP_WRITE_MODE": ocapProposeOnly ? "propose_only" : "direct",
            ]
        }
        if client.includesStdioTypeField {
            entry["type"] = "stdio"
        }
        return entry
    }

    private static func tomlQuoted(_ value: String) -> String {
        var escaped = value
        escaped = escaped.replacingOccurrences(of: "\\", with: "\\\\")
        escaped = escaped.replacingOccurrences(of: "\"", with: "\\\"")
        escaped = escaped.replacingOccurrences(of: "\n", with: "\\n")
        escaped = escaped.replacingOccurrences(of: "\r", with: "\\r")
        escaped = escaped.replacingOccurrences(of: "\t", with: "\\t")
        return "\"\(escaped)\""
    }

    static func tomlServerSection(
        executablePath: String,
        libraryPath: String?,
        policy: MCPWritePolicy,
        toolset: MCPToolset = .full,
        allowRoots: [String] = [],
        ocapProposeOnly: Bool = true
    ) -> String {
        let args = mcpArguments(
            libraryPath: libraryPath,
            policy: policy,
            toolset: toolset,
            allowRoots: allowRoots
        )
            .map { tomlQuoted($0) }
            .joined(separator: ", ")
        var block = """
        [mcp_servers.trove]
        command = \(tomlQuoted(executablePath))
        args = [\(args)]
        """
        if policy.allowsWrite {
            let mode = ocapProposeOnly ? "propose_only" : "direct"
            block += "\nenv = { TROVE_MCP_WRITE_MODE = \(tomlQuoted(mode)) }"
        }
        return block
    }

    static func snippetJSONString(
        for client: MCPClientKind = .claudeDesktop,
        executablePath: String,
        libraryPath: String?,
        policy: MCPWritePolicy,
        toolset: MCPToolset = .full,
        allowRoots: [String] = [],
        ocapProposeOnly: Bool = true
    ) -> String {
        if client.configFormat == .toml {
            return tomlServerSection(
                executablePath: executablePath,
                libraryPath: libraryPath,
                policy: policy,
                toolset: toolset,
                allowRoots: allowRoots,
                ocapProposeOnly: ocapProposeOnly
            )
        }
        let root: [String: Any] = [
            client.jsonServersRootKey: [
                "trove": serverEntryObject(
                    for: client,
                    executablePath: executablePath,
                    libraryPath: libraryPath,
                    policy: policy,
                    toolset: toolset,
                    allowRoots: allowRoots,
                    ocapProposeOnly: ocapProposeOnly
                ),
            ],
        ]
        guard let data = try? JSONSerialization.data(
            withJSONObject: root,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        ),
              let str = String(data: data, encoding: .utf8)
        else {
            return "{}"
        }
        return str
    }

    private static func parseTOMLHeaderName(from line: String) -> String? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("[") else { return nil }
        guard !trimmed.hasPrefix("[[") else { return nil }
        // Strip trailing inline comment outside quotes if any
        var inQuote = false
        var escaped = false
        var closeBracketIdx: String.Index? = nil
        for idx in trimmed.indices {
            let ch = trimmed[idx]
            if escaped {
                escaped = false
                continue
            }
            if ch == "\\" && inQuote {
                escaped = true
                continue
            }
            if ch == "\"" {
                inQuote.toggle()
            } else if ch == "]" && !inQuote {
                closeBracketIdx = idx
                break
            }
        }
        guard let endIdx = closeBracketIdx else { return nil }
        let after = trimmed[trimmed.index(after: endIdx)...].trimmingCharacters(in: .whitespaces)
        guard after.isEmpty || after.hasPrefix("#") else { return nil }
        let startIdx = trimmed.index(after: trimmed.startIndex)
        return String(trimmed[startIdx..<endIdx]).trimmingCharacters(in: .whitespaces)
    }

    private static func isTroveTOMLSectionHeader(_ headerName: String) -> Bool {
        headerName == "mcp_servers.trove" || headerName == "mcp_servers.\"trove\""
    }

    private static func otherTOMLMCPServerNames(in lines: [String]) -> [String] {
        var names = Set<String>()
        for line in lines {
            guard let header = parseTOMLHeaderName(from: line) else { continue }
            guard header.hasPrefix("mcp_servers.") else { continue }
            let rest = String(header.dropFirst("mcp_servers.".count))
            let firstSeg = rest.split(separator: ".", maxSplits: 1).first.map(String.init) ?? rest
            let cleaned = firstSeg.trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
            if !cleaned.isEmpty && cleaned != "trove" {
                names.insert(cleaned)
            }
        }
        return names.sorted()
    }

    private static func findTroveTOMLSectionRange(in lines: [String]) -> Range<Int>? {
        var startLine: Int? = nil
        for i in lines.indices {
            guard let header = parseTOMLHeaderName(from: lines[i]) else { continue }
            if isTroveTOMLSectionHeader(header) {
                startLine = i
                break
            }
        }
        guard let start = startLine else { return nil }
        var end = lines.count
        if start + 1 < lines.count {
            for i in (start + 1)..<lines.count {
                let trimmed = lines[i].trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("[") {
                    end = i
                    break
                }
            }
        }
        // Keep a trailing blank separator line outside the replaced range if followed by another section
        while end > start + 1 && lines[end - 1].trimmingCharacters(in: .whitespaces).isEmpty {
            end -= 1
        }
        return start..<end
    }

    static func hasTroveServerEntry(
        client: MCPClientKind,
        targetURLOverride: URL? = nil
    ) -> Bool {
        let targetURL = (targetURLOverride ?? client.defaultConfigURL).standardizedFileURL
        guard FileManager.default.fileExists(atPath: targetURL.path),
              let data = try? Data(contentsOf: targetURL)
        else {
            return false
        }
        if client.configFormat == .toml {
            guard let text = String(data: data, encoding: .utf8) else { return false }
            let lines = text.components(separatedBy: .newlines)
            return findTroveTOMLSectionRange(in: lines) != nil
        }
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let servers = root[client.jsonServersRootKey] as? [String: Any]
        else {
            return false
        }
        return servers["trove"] != nil
    }

    /// Returns `true` when the client's existing on-disk config already matches the current policy,
    /// toolset, library path, allow-roots, and write mode.
    static func clientConfigMatchesExpected(
        client: MCPClientKind,
        executablePath: String,
        libraryPath: String?,
        policy: MCPWritePolicy,
        toolset: MCPToolset = .full,
        allowRoots: [String] = [],
        ocapProposeOnly: Bool = true,
        targetURLOverride: URL? = nil
    ) -> Bool {
        let targetURL = (targetURLOverride ?? client.defaultConfigURL).standardizedFileURL
        guard FileManager.default.fileExists(atPath: targetURL.path),
              let data = try? Data(contentsOf: targetURL)
        else {
            return false
        }
        if client.configFormat == .toml {
            guard let text = String(data: data, encoding: .utf8) else { return false }
            let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
            let lines = normalized.components(separatedBy: "\n")
            guard let range = findTroveTOMLSectionRange(in: lines) else { return false }
            let actualBlock = lines[range].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            let expectedBlock = tomlServerSection(
                executablePath: executablePath,
                libraryPath: libraryPath,
                policy: policy,
                toolset: toolset,
                allowRoots: allowRoots,
                ocapProposeOnly: ocapProposeOnly
            ).trimmingCharacters(in: .whitespacesAndNewlines)
            return actualBlock == expectedBlock
        }
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let servers = root[client.jsonServersRootKey] as? [String: Any],
              let actual = servers["trove"] as? [String: Any]
        else {
            return false
        }
        let expected = serverEntryObject(
            for: client,
            executablePath: executablePath,
            libraryPath: libraryPath,
            policy: policy,
            toolset: toolset,
            allowRoots: allowRoots,
            ocapProposeOnly: ocapProposeOnly
        )
        guard (actual["command"] as? String) == (expected["command"] as? String),
              (actual["args"] as? [String]) == (expected["args"] as? [String])
        else {
            return false
        }
        let actualEnv = (actual["env"] as? [String: String]) ?? [:]
        let expectedEnv = (expected["env"] as? [String: String]) ?? [:]
        if actualEnv["TROVE_MCP_WRITE_MODE"] != expectedEnv["TROVE_MCP_WRITE_MODE"] {
            return false
        }
        if client.includesStdioTypeField, (actual["type"] as? String) != "stdio" {
            return false
        }
        return true
    }

    /// Safely merges the Trove server entry into an MCP client config file (JSON or Codex TOML).
    /// - Preserves every existing top-level key and every other MCP server entry untouched.
    /// - Creates a non-overwriting backup (`<config>.bak` on first write, timestamped `.bak` thereafter) BEFORE writing.
    /// - Refuses to overwrite invalid or non-object JSON files.
    static func writeClientConfig(
        client: MCPClientKind,
        executablePath: String,
        libraryPath: String?,
        policy: MCPWritePolicy,
        toolset: MCPToolset = .full,
        allowRoots: [String] = [],
        ocapProposeOnly: Bool = true,
        targetURLOverride: URL? = nil
    ) -> Result<MCPConfigWriteResult, MCPConfigWriteError> {
        let targetURL = (targetURLOverride ?? client.defaultConfigURL).standardizedFileURL
        let fm = FileManager.default
        let fileExists = fm.fileExists(atPath: targetURL.path)

        if client.configFormat == .toml {
            return writeTOMLClientConfig(
                targetURL: targetURL,
                fileExists: fileExists,
                executablePath: executablePath,
                libraryPath: libraryPath,
                policy: policy,
                toolset: toolset,
                allowRoots: allowRoots,
                ocapProposeOnly: ocapProposeOnly
            )
        }

        let serversKey = client.jsonServersRootKey
        var rootDict: [String: Any] = [:]
        var serversDict: [String: Any] = [:]
        var backupURL: URL? = nil

        if fileExists {
            let existingData: Data
            do {
                existingData = try Data(contentsOf: targetURL)
            } catch {
                return .failure(.invalidExistingJSON(error.localizedDescription))
            }

            let trimmed = String(data: existingData, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !trimmed.isEmpty {
                let parsed: Any
                do {
                    parsed = try JSONSerialization.jsonObject(with: existingData)
                } catch {
                    return .failure(.invalidExistingJSON(error.localizedDescription))
                }
                guard let dict = parsed as? [String: Any] else {
                    return .failure(.invalidExistingJSON(TroveL10n.t("mcp.err.top_not_obj", fallback: "顶层 JSON 不是对象 ({...})")))
                }
                rootDict = dict
                if let rawServers = dict[serversKey] {
                    guard let existingServers = rawServers as? [String: Any] else {
                        return .failure(.invalidServersObject(TroveL10n.f("mcp.err.servers_not_obj", fallback: "%@ 不是 JSON 对象", serversKey)))
                    }
                    serversDict = existingServers
                }
            }

            // Never overwrite an existing `.bak` original backup; use timestamped backup if `.bak` already exists.
            let bak = MCPConfigBackupPolicy.nextBackupURL(for: targetURL)
            do {
                try existingData.write(to: bak, options: .atomic)
                backupURL = bak
            } catch {
                return .failure(.backupFailed(error.localizedDescription))
            }
        } else {
            do {
                try fm.createDirectory(
                    at: targetURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
            } catch {
                return .failure(.writeFailed(error.localizedDescription))
            }
        }

        let preservedOthers = serversDict.keys
            .filter { $0 != "trove" }
            .sorted()

        serversDict["trove"] = serverEntryObject(
            for: client,
            executablePath: executablePath,
            libraryPath: libraryPath,
            policy: policy,
            toolset: toolset,
            allowRoots: allowRoots,
            ocapProposeOnly: ocapProposeOnly
        )
        rootDict[serversKey] = serversDict

        let outputData: Data
        do {
            var encoded = try JSONSerialization.data(
                withJSONObject: rootDict,
                options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            )
            encoded.append(0x0A) // trailing newline
            outputData = encoded
        } catch {
            return .failure(.writeFailed(error.localizedDescription))
        }

        do {
            try outputData.write(to: targetURL, options: .atomic)
        } catch {
            return .failure(.writeFailed(error.localizedDescription))
        }

        return .success(MCPConfigWriteResult(
            configURL: targetURL,
            backupURL: backupURL,
            preservedOtherServers: preservedOthers,
            createdNewFile: !fileExists
        ))
    }

    private static func writeTOMLClientConfig(
        targetURL: URL,
        fileExists: Bool,
        executablePath: String,
        libraryPath: String?,
        policy: MCPWritePolicy,
        toolset: MCPToolset = .full,
        allowRoots: [String] = [],
        ocapProposeOnly: Bool = true
    ) -> Result<MCPConfigWriteResult, MCPConfigWriteError> {
        let fm = FileManager.default
        let sectionBlock = tomlServerSection(
            executablePath: executablePath,
            libraryPath: libraryPath,
            policy: policy,
            toolset: toolset,
            allowRoots: allowRoots,
            ocapProposeOnly: ocapProposeOnly
        )
        let sectionLines = sectionBlock.components(separatedBy: .newlines)

        var existingText = ""
        var backupURL: URL? = nil

        if fileExists {
            let existingData: Data
            do {
                existingData = try Data(contentsOf: targetURL)
            } catch {
                return .failure(.writeFailed(error.localizedDescription))
            }
            guard let decoded = String(data: existingData, encoding: .utf8) else {
                return .failure(.writeFailed(TroveL10n.t("mcp.err.toml_utf8", fallback: "无法以 UTF-8 解码现有 TOML 配置文件")))
            }
            existingText = decoded

            let bak = MCPConfigBackupPolicy.nextBackupURL(for: targetURL)
            do {
                try existingData.write(to: bak, options: .atomic)
                backupURL = bak
            } catch {
                return .failure(.backupFailed(error.localizedDescription))
            }
        } else {
            do {
                try fm.createDirectory(
                    at: targetURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
            } catch {
                return .failure(.writeFailed(error.localizedDescription))
            }
        }

        let normalized = existingText.replacingOccurrences(of: "\r\n", with: "\n")
        var lines = normalized.isEmpty ? [] : normalized.components(separatedBy: "\n")
        if lines.last == "" {
            lines.removeLast()
        }

        let preservedOthers = otherTOMLMCPServerNames(in: lines)
        if let range = findTroveTOMLSectionRange(in: lines) {
            lines.replaceSubrange(range, with: sectionLines)
        } else {
            if !lines.isEmpty {
                while lines.last?.trimmingCharacters(in: .whitespaces).isEmpty == true {
                    lines.removeLast()
                }
                if !lines.isEmpty {
                    lines.append("")
                }
            }
            lines.append(contentsOf: sectionLines)
        }

        let finalText = lines.joined(separator: "\n") + "\n"
        do {
            try Data(finalText.utf8).write(to: targetURL, options: .atomic)
        } catch {
            return .failure(.writeFailed(error.localizedDescription))
        }

        return .success(MCPConfigWriteResult(
            configURL: targetURL,
            backupURL: backupURL,
            preservedOtherServers: preservedOthers,
            createdNewFile: !fileExists
        ))
    }

    /// Safely removes ONLY the Trove server entry from an MCP client config file,
    /// keeping every other top-level key and server untouched and creating a non-overwriting backup first.
    static func removeClientConfig(
        client: MCPClientKind,
        targetURLOverride: URL? = nil
    ) -> Result<MCPConfigRemoveResult, MCPConfigWriteError> {
        let targetURL = (targetURLOverride ?? client.defaultConfigURL).standardizedFileURL
        let fm = FileManager.default
        guard fm.fileExists(atPath: targetURL.path) else {
            return .success(MCPConfigRemoveResult(
                configURL: targetURL,
                backupURL: nil,
                removed: false,
                preservedOtherServers: []
            ))
        }

        if client.configFormat == .toml {
            return removeTOMLClientConfig(targetURL: targetURL)
        }

        let serversKey = client.jsonServersRootKey
        let existingData: Data
        do {
            existingData = try Data(contentsOf: targetURL)
        } catch {
            return .failure(.invalidExistingJSON(error.localizedDescription))
        }

        let trimmed = String(data: existingData, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty else {
            return .success(MCPConfigRemoveResult(
                configURL: targetURL,
                backupURL: nil,
                removed: false,
                preservedOtherServers: []
            ))
        }

        let parsed: Any
        do {
            parsed = try JSONSerialization.jsonObject(with: existingData)
        } catch {
            return .failure(.invalidExistingJSON(error.localizedDescription))
        }
        guard var rootDict = parsed as? [String: Any] else {
            return .failure(.invalidExistingJSON(TroveL10n.t("mcp.err.top_not_obj", fallback: "顶层 JSON 不是对象 ({...})")))
        }

        guard let rawServers = rootDict[serversKey] else {
            return .success(MCPConfigRemoveResult(
                configURL: targetURL,
                backupURL: nil,
                removed: false,
                preservedOtherServers: []
            ))
        }
        guard var serversDict = rawServers as? [String: Any] else {
            return .failure(.invalidServersObject(TroveL10n.f("mcp.err.servers_not_obj", fallback: "%@ 不是 JSON 对象", serversKey)))
        }

        guard serversDict["trove"] != nil else {
            return .success(MCPConfigRemoveResult(
                configURL: targetURL,
                backupURL: nil,
                removed: false,
                preservedOtherServers: serversDict.keys.sorted()
            ))
        }

        let bak = MCPConfigBackupPolicy.nextBackupURL(for: targetURL)
        do {
            try existingData.write(to: bak, options: .atomic)
        } catch {
            return .failure(.backupFailed(error.localizedDescription))
        }

        serversDict.removeValue(forKey: "trove")
        rootDict[serversKey] = serversDict
        let preservedOthers = serversDict.keys.sorted()

        let outputData: Data
        do {
            var encoded = try JSONSerialization.data(
                withJSONObject: rootDict,
                options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            )
            encoded.append(0x0A)
            outputData = encoded
        } catch {
            return .failure(.writeFailed(error.localizedDescription))
        }

        do {
            try outputData.write(to: targetURL, options: .atomic)
        } catch {
            return .failure(.writeFailed(error.localizedDescription))
        }

        return .success(MCPConfigRemoveResult(
            configURL: targetURL,
            backupURL: bak,
            removed: true,
            preservedOtherServers: preservedOthers
        ))
    }

    private static func removeTOMLClientConfig(
        targetURL: URL
    ) -> Result<MCPConfigRemoveResult, MCPConfigWriteError> {
        let existingData: Data
        do {
            existingData = try Data(contentsOf: targetURL)
        } catch {
            return .failure(.writeFailed(error.localizedDescription))
        }
        guard let existingText = String(data: existingData, encoding: .utf8) else {
            return .failure(.writeFailed(TroveL10n.t("mcp.err.toml_utf8", fallback: "无法以 UTF-8 解码现有 TOML 配置文件")))
        }
        let normalized = existingText.replacingOccurrences(of: "\r\n", with: "\n")
        var lines = normalized.components(separatedBy: "\n")
        if lines.last == "" {
            lines.removeLast()
        }
        let preservedOthers = otherTOMLMCPServerNames(in: lines)
        guard let range = findTroveTOMLSectionRange(in: lines) else {
            return .success(MCPConfigRemoveResult(
                configURL: targetURL,
                backupURL: nil,
                removed: false,
                preservedOtherServers: preservedOthers
            ))
        }

        let bak = MCPConfigBackupPolicy.nextBackupURL(for: targetURL)
        do {
            try existingData.write(to: bak, options: .atomic)
        } catch {
            return .failure(.backupFailed(error.localizedDescription))
        }

        lines.removeSubrange(range)
        // Clean up duplicate blank lines around the splice point
        let spliceIdx = min(range.lowerBound, lines.count)
        if spliceIdx > 0 && spliceIdx < lines.count
            && lines[spliceIdx - 1].trimmingCharacters(in: .whitespaces).isEmpty
            && lines[spliceIdx].trimmingCharacters(in: .whitespaces).isEmpty
        {
            lines.remove(at: spliceIdx)
        }
        while lines.last?.trimmingCharacters(in: .whitespaces).isEmpty == true {
            lines.removeLast()
        }
        while lines.first?.trimmingCharacters(in: .whitespaces).isEmpty == true {
            lines.removeFirst()
        }

        let finalText = lines.isEmpty ? "" : (lines.joined(separator: "\n") + "\n")
        do {
            try Data(finalText.utf8).write(to: targetURL, options: .atomic)
        } catch {
            return .failure(.writeFailed(error.localizedDescription))
        }

        return .success(MCPConfigRemoveResult(
            configURL: targetURL,
            backupURL: bak,
            removed: true,
            preservedOtherServers: preservedOthers
        ))
    }

    /// Executes a non-blocking JSON-RPC 2.0 `initialize` + `tools/list` probe against the resolved
    /// `--mcp` executable to confirm the entrypoint launches cleanly and returns tools.
    nonisolated static func testEntrypoint(
        executablePath: String,
        libraryPath: String?,
        policy: MCPWritePolicy,
        toolset: MCPToolset = .full,
        allowRoots: [String] = []
    ) async -> MCPEntrypointTestResult {
        let args = mcpArguments(
            libraryPath: libraryPath,
            policy: policy,
            toolset: toolset,
            allowRoots: allowRoots
        )
        let hasLibraryPath = !(libraryPath?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let result = runEntrypointProbeSync(
                    executablePath: executablePath,
                    arguments: args,
                    hasLibraryPath: hasLibraryPath
                )
                continuation.resume(returning: result)
            }
        }
    }

    nonisolated private static func runEntrypointProbeSync(
        executablePath: String,
        arguments: [String],
        hasLibraryPath: Bool
    ) -> MCPEntrypointTestResult {
        let t0 = CFAbsoluteTimeGetCurrent()
        guard FileManager.default.isExecutableFile(atPath: executablePath) else {
            return MCPEntrypointTestResult(
                ok: false,
                serverName: nil,
                serverVersion: nil,
                toolCount: 0,
                elapsedMs: 0,
                message: TroveL10n.f("mcp.probe.no_exec", fallback: "入口可执行文件不存在或无执行权限：%@", executablePath),
                isPermissionDeniedHint: false
            )
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executablePath)
        proc.arguments = arguments
        proc.environment = ProcessInfo.processInfo.environment

        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        do {
            try proc.run()
        } catch {
            let desc = error.localizedDescription
            let isPerm = desc.lowercased().contains("permission") || desc.contains("EPERM")
            return MCPEntrypointTestResult(
                ok: false,
                serverName: nil,
                serverVersion: nil,
                toolCount: 0,
                elapsedMs: Int(((CFAbsoluteTimeGetCurrent() - t0) * 1000.0).rounded()),
                message: TroveL10n.f("mcp.probe.launch_err", fallback: "无法启动 MCP 入口进程：%@", desc),
                isPermissionDeniedHint: isPerm
            )
        }

        let outBox = MCPProcessDataBox()
        let errBox = MCPProcessDataBox()
        let timedOutBox = MCPProcessFlagBox()
        let procBox = MCPProcessRefBox(proc)

        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            outBox.set((try? outPipe.fileHandleForReading.readToEnd()) ?? Data())
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            errBox.set((try? errPipe.fileHandleForReading.readToEnd()) ?? Data())
            group.leave()
        }

        let timeoutWork = DispatchWorkItem {
            if procBox.process.isRunning {
                timedOutBox.set(true)
                procBox.process.terminate()
            }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 5.0, execute: timeoutWork)

        let probeRequests: [[String: Any]] = [
            [
                "jsonrpc": "2.0",
                "id": 1,
                "method": "initialize",
                "params": [
                    "protocolVersion": "2024-11-05",
                    "capabilities": [:],
                    "clientInfo": ["name": "TroveSettingsSelfTest", "version": "1.0"],
                ],
            ],
            [
                "jsonrpc": "2.0",
                "method": "notifications/initialized",
                "params": [:],
            ],
            [
                "jsonrpc": "2.0",
                "id": 2,
                "method": "tools/list",
                "params": [:],
            ],
        ]

        var payload = Data()
        for req in probeRequests {
            if let d = try? JSONSerialization.data(withJSONObject: req) {
                payload.append(d)
                payload.append(0x0A)
            }
        }
        try? inPipe.fileHandleForWriting.write(contentsOf: payload)
        try? inPipe.fileHandleForWriting.close()

        proc.waitUntilExit()
        timeoutWork.cancel()
        group.wait()

        let elapsedMs = Int(((CFAbsoluteTimeGetCurrent() - t0) * 1000.0).rounded())
        let stdoutText = String(data: outBox.get(), encoding: .utf8) ?? ""
        let stderrText = String(data: errBox.get(), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let permHint = stderrText.contains("Operation not permitted")
            || stderrText.contains("EPERM")
            || stderrText.lowercased().contains("permission denied")

        if timedOutBox.get() {
            return MCPEntrypointTestResult(
                ok: false,
                serverName: nil,
                serverVersion: nil,
                toolCount: 0,
                elapsedMs: elapsedMs,
                message: TroveL10n.t("mcp.probe.timeout", fallback: "MCP 入口自检超时（>5s），请确认应用路径与权限正常后重试"),
                isPermissionDeniedHint: permHint
            )
        }

        var responsesById: [Int: [String: Any]] = [:]
        for line in stdoutText.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("{"),
                  let d = trimmed.data(using: .utf8),
                  let obj = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
                  let idNum = obj["id"] as? NSNumber
            else { continue }
            responsesById[idNum.intValue] = obj
        }

        let initResult = responsesById[1]?["result"] as? [String: Any]
        let serverInfo = initResult?["serverInfo"] as? [String: Any]
        let serverName = serverInfo?["name"] as? String
        let serverVersion = serverInfo?["version"] as? String
        let toolsResult = responsesById[2]?["result"] as? [String: Any]
        let toolsArray = (toolsResult?["tools"] as? [[String: Any]]) ?? []

        if proc.terminationStatus == 0 && serverName != nil && !toolsArray.isEmpty {
            let verSuffix = (serverVersion?.isEmpty == false) ? " \(serverVersion!)" : ""
            let serverLabel = "\(serverName ?? "trove")\(verSuffix)"
            let msg = hasLibraryPath
                ? TroveL10n.f(
                    "mcp.probe.ok",
                    fallback: "入口测试通过 · %@ · 返回 %d 个工具（%d ms）",
                    serverLabel,
                    toolsArray.count,
                    elapsedMs
                )
                : TroveL10n.f(
                    "mcp.probe.ok_nolib",
                    fallback: "入口测试通过 · %@ · 返回 %d 个工具（%d ms） · 当前未附带 --lib，离线运行需先打开资源库",
                    serverLabel,
                    toolsArray.count,
                    elapsedMs
                )
            return MCPEntrypointTestResult(
                ok: true,
                serverName: serverName,
                serverVersion: serverVersion,
                toolCount: toolsArray.count,
                elapsedMs: elapsedMs,
                message: msg,
                isPermissionDeniedHint: false
            )
        }

        let errSummary = stderrText.isEmpty
            ? TroveL10n.f("mcp.probe.exit_code", fallback: "退出码 %d", Int(proc.terminationStatus))
            : String(stderrText.prefix(160))
        return MCPEntrypointTestResult(
            ok: false,
            serverName: serverName,
            serverVersion: serverVersion,
            toolCount: toolsArray.count,
            elapsedMs: elapsedMs,
            message: TroveL10n.f("mcp.probe.handshake_err", fallback: "MCP 入口握手未通过（%@）", errSummary),
            isPermissionDeniedHint: permHint
        )
    }
}
