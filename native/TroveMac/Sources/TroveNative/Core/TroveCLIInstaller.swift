import Combine
import Darwin
import Foundation

enum TroveCLIInstallLocation: String, CaseIterable, Identifiable, Sendable {
    case userLocalBin = "user_local"
    case usrLocalBin = "usr_local"

    var id: String { rawValue }

    var displayLabel: String {
        switch self {
        case .userLocalBin: return "~/.local/bin/trove"
        case .usrLocalBin: return "/usr/local/bin/trove"
        }
    }

    var shortLabel: String {
        switch self {
        case .userLocalBin: return "~/.local/bin"
        case .usrLocalBin: return "/usr/local/bin"
        }
    }

    var targetURL: URL {
        switch self {
        case .userLocalBin:
            return FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".local/bin/trove")
                .standardizedFileURL
        case .usrLocalBin:
            return URL(fileURLWithPath: "/usr/local/bin/trove").standardizedFileURL
        }
    }

    var parentDirectoryURL: URL {
        targetURL.deletingLastPathComponent()
    }
}

enum TroveCLIInstallStatus: Equatable, Sendable {
    case installed(linkPath: String, targetPath: String)
    case installedOtherTrove(linkPath: String, targetPath: String)
    case conflictNonTrove(linkPath: String)
    case notInstalled

    var isInstalledForTrove: Bool {
        switch self {
        case .installed, .installedOtherTrove: return true
        case .conflictNonTrove, .notInstalled: return false
        }
    }
}

/// Manages one-click symlink installation / uninstallation of the bundled sibling `trove` CLI binary
/// (`Bundle.main.executableURL` parent directory `/trove`) into `/usr/local/bin/trove` or `~/.local/bin/trove`.
/// Never overwrites or removes unrelated non-Trove binaries.
@MainActor
final class TroveCLIInstaller: ObservableObject {
    static let shared = TroveCLIInstaller()

    private static let locationDefaultsKey = "trove.cli.installLocation"

    @Published var selectedLocation: TroveCLIInstallLocation {
        didSet {
            guard selectedLocation != oldValue else { return }
            UserDefaults.standard.set(selectedLocation.rawValue, forKey: Self.locationDefaultsKey)
            refreshStatus()
        }
    }

    @Published private(set) var status: TroveCLIInstallStatus = .notInstalled
    @Published private(set) var isBundledCLIAvailable: Bool = false
    @Published private(set) var bundledCLIPath: String = ""
    @Published private(set) var lastMessage: String? = nil
    @Published private(set) var lastMessageIsError: Bool = false
    @Published private(set) var copiedCommandFeedback: Bool = false

    private init() {
        let raw = UserDefaults.standard.string(forKey: Self.locationDefaultsKey) ?? ""
        self.selectedLocation = TroveCLIInstallLocation(rawValue: raw) ?? .userLocalBin
        refreshStatus()
    }

    nonisolated static func resolvedBundledCLIURL(executableURL: URL? = Bundle.main.executableURL) -> URL {
        if let execDir = executableURL?.standardizedFileURL.deletingLastPathComponent() {
            return execDir.appendingPathComponent("trove").standardizedFileURL
        }
        return URL(fileURLWithPath: "/Applications/Trove.app/Contents/MacOS/trove")
    }

    nonisolated static func inspectStatus(
        at location: TroveCLIInstallLocation,
        expectedBundledCLIURL: URL
    ) -> TroveCLIInstallStatus {
        let fm = FileManager.default
        let targetPath = location.targetURL.path
        let expectedPath = expectedBundledCLIURL.standardizedFileURL.path

        // Check lstat (handles broken symlinks too, whereas fileExists returns false for dangling links).
        var st = stat()
        guard lstat(targetPath, &st) == 0 else {
            return .notInstalled
        }

        let isSymlink = (st.st_mode & S_IFMT) == S_IFLNK
        if isSymlink, let rawDest = try? fm.destinationOfSymbolicLink(atPath: targetPath) {
            let resolvedDest: String = {
                if rawDest.hasPrefix("/") {
                    return URL(fileURLWithPath: rawDest).standardizedFileURL.path
                }
                return URL(fileURLWithPath: rawDest, relativeTo: location.parentDirectoryURL).standardizedFileURL.path
            }()
            if resolvedDest == expectedPath {
                return .installed(linkPath: targetPath, targetPath: resolvedDest)
            }
            if isTroveManagedCLITarget(resolvedDest) {
                return .installedOtherTrove(linkPath: targetPath, targetPath: resolvedDest)
            }
            return .conflictNonTrove(linkPath: targetPath)
        }
        return .conflictNonTrove(linkPath: targetPath)
    }

    private nonisolated static func isTroveManagedCLITarget(_ resolvedPath: String) -> Bool {
        let lower = resolvedPath.lowercased()
        return (lower.contains("trove.app/contents/macos/trove") || lower.contains("trovenative.app/contents/macos/trove"))
            && URL(fileURLWithPath: resolvedPath).lastPathComponent == "trove"
    }

    func refreshStatus() {
        let bundled = Self.resolvedBundledCLIURL()
        bundledCLIPath = bundled.path
        isBundledCLIAvailable = FileManager.default.isExecutableFile(atPath: bundled.path)
        status = Self.inspectStatus(at: selectedLocation, expectedBundledCLIURL: bundled)
    }

    var isSelectedLocationInPATH: Bool {
        let pathEnv = ProcessInfo.processInfo.environment["PATH"] ?? ""
        let targetDir = selectedLocation.parentDirectoryURL.standardizedFileURL.path
        return pathEnv.split(separator: ":").contains { entry in
            URL(fileURLWithPath: (String(entry) as NSString).expandingTildeInPath).standardizedFileURL.path == targetDir
        }
    }

    func installShellCommand(for location: TroveCLIInstallLocation? = nil) -> String {
        let loc = location ?? selectedLocation
        let src = shellQuote(bundledCLIPath.isEmpty ? Self.resolvedBundledCLIURL().path : bundledCLIPath)
        let dst = shellQuote(loc.targetURL.path)
        let dir = shellQuote(loc.parentDirectoryURL.path)
        if loc == .usrLocalBin && !FileManager.default.isWritableFile(atPath: loc.parentDirectoryURL.path) {
            return "sudo mkdir -p \(dir) && sudo ln -sf \(src) \(dst)"
        }
        return "mkdir -p \(dir) && ln -sf \(src) \(dst)"
    }

    func copyInstallCommand(appState: AppState? = nil) {
        let cmd = installShellCommand()
        TrovePasteboard.copy(cmd)
        copiedCommandFeedback = true
        lastMessageIsError = false
        lastMessage = TroveL10n.t("cli.toast.copied_cmd", fallback: "已复制 trove CLI 安装命令")
        appState?.showToast(lastMessage ?? "")
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            self.copiedCommandFeedback = false
        }
    }

    @discardableResult
    func install(appState: AppState? = nil) -> Bool {
        refreshStatus()
        guard isBundledCLIAvailable else {
            let msg = TroveL10n.t(
                "cli.err.not_bundled",
                fallback: "当前应用包未内置同级 trove CLI 可执行文件，可使用下方命令或安装正式发行包"
            )
            lastMessageIsError = true
            lastMessage = msg
            appState?.showToast(msg, severity: .warning)
            return false
        }

        if case .conflictNonTrove(let conflictPath) = status {
            let msg = TroveL10n.f(
                "cli.err.conflict",
                fallback: "目标位置已存在非 Trove 文件（%@），已拒绝覆盖",
                conflictPath
            )
            lastMessageIsError = true
            lastMessage = msg
            appState?.showToast(msg, severity: .warning)
            return false
        }

        let fm = FileManager.default
        let dirURL = selectedLocation.parentDirectoryURL
        let linkURL = selectedLocation.targetURL

        if selectedLocation == .usrLocalBin {
            var isDir: ObjCBool = false
            let dirExists = fm.fileExists(atPath: dirURL.path, isDirectory: &isDir) && isDir.boolValue
            let writable = dirExists ? fm.isWritableFile(atPath: dirURL.path) : fm.isWritableFile(atPath: "/usr/local")
            if !writable {
                let msg = TroveL10n.t(
                    "cli.err.need_sudo",
                    fallback: "写入 /usr/local/bin 需要管理员权限：请复制下方安装命令在终端执行，或切换至免权限的 ~/.local/bin"
                )
                lastMessageIsError = true
                lastMessage = msg
                appState?.showToast(msg, severity: .warning)
                return false
            }
        }

        do {
            try fm.createDirectory(at: dirURL, withIntermediateDirectories: true)
            var st = stat()
            if lstat(linkURL.path, &st) == 0 {
                try fm.removeItem(at: linkURL)
            }
            try fm.createSymbolicLink(atPath: linkURL.path, withDestinationPath: bundledCLIPath)
            refreshStatus()
            let msg = TroveL10n.f(
                "cli.toast.installed",
                fallback: "已安装 trove 命令行工具至 %@",
                selectedLocation.displayLabel
            )
            lastMessageIsError = false
            lastMessage = msg
            appState?.showToast(msg, severity: .success)
            TroveDiagnostics.shared.log("Installed trove CLI symlink at \(linkURL.path)", level: .info, category: .app)
            return true
        } catch {
            let msg = TroveL10n.f("cli.err.install_failed", fallback: "安装 trove CLI 失败：%@", error.localizedDescription)
            lastMessageIsError = true
            lastMessage = msg
            appState?.showToast(msg, severity: .warning)
            return false
        }
    }

    @discardableResult
    func uninstall(appState: AppState? = nil) -> Bool {
        refreshStatus()
        guard status.isInstalledForTrove else {
            let msg = TroveL10n.t("cli.err.not_installed", fallback: "当前位置未检测到 Trove 安装的 CLI 符号链接")
            lastMessageIsError = false
            lastMessage = msg
            return false
        }
        let linkURL = selectedLocation.targetURL
        do {
            try FileManager.default.removeItem(at: linkURL)
            refreshStatus()
            let msg = TroveL10n.f(
                "cli.toast.uninstalled",
                fallback: "已卸载 %@",
                selectedLocation.displayLabel
            )
            lastMessageIsError = false
            lastMessage = msg
            appState?.showToast(msg, severity: .info)
            TroveDiagnostics.shared.log("Uninstalled trove CLI symlink at \(linkURL.path)", level: .info, category: .app)
            return true
        } catch {
            let msg = TroveL10n.f("cli.err.uninstall_failed", fallback: "卸载 trove CLI 失败：%@", error.localizedDescription)
            lastMessageIsError = true
            lastMessage = msg
            appState?.showToast(msg, severity: .warning)
            return false
        }
    }

    private func shellQuote(_ value: String) -> String {
        var escaped = value
        escaped = escaped.replacingOccurrences(of: "\\", with: "\\\\")
        escaped = escaped.replacingOccurrences(of: "\"", with: "\\\"")
        escaped = escaped.replacingOccurrences(of: "$", with: "\\$")
        escaped = escaped.replacingOccurrences(of: "`", with: "\\`")
        return "\"\(escaped)\""
    }
}
