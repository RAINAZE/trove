import Combine
import Foundation
import ServiceManagement

/// Manages macOS Launch at Login via Apple's native `SMAppService.mainApp` (macOS 15+, zero third-party deps).
/// Safely tolerates unbundled CLI/verify execution and ad-hoc signing errors without crashing.
@MainActor
final class TroveLaunchAtLoginManager: ObservableObject {
    static let shared = TroveLaunchAtLoginManager()

    @Published private(set) var status: SMAppService.Status = .notRegistered
    @Published private(set) var lastErrorMessage: String? = nil

    var isBundleSupported: Bool {
        #if TROVE_VERIFY
        return false
        #else
        return Bundle.main.bundleURL.pathExtension.lowercased() == "app"
        #endif
    }

    var isEnabled: Bool {
        status == .enabled
    }

    var requiresApproval: Bool {
        status == .requiresApproval
    }

    var statusDescription: String {
        guard isBundleSupported else {
            return TroveL10n.t(
                "login.status.unbundled",
                fallback: "仅在作为 macOS 应用程序包（.app）运行时支持系统登录项管理"
            )
        }
        switch status {
        case .enabled:
            return TroveL10n.t(
                "login.status.enabled",
                fallback: "已开启，登录 macOS 时将自动启动 Trove"
            )
        case .requiresApproval:
            return TroveL10n.t(
                "login.status.requires_approval",
                fallback: "需要在「系统设置 → 通用 → 登录项与扩展」中允许 Trove"
            )
        case .notRegistered:
            return TroveL10n.t(
                "login.status.disabled",
                fallback: "登录 macOS 时不自动启动"
            )
        case .notFound:
            return TroveL10n.t(
                "login.status.not_found",
                fallback: "未找到应用登录项，建议将 Trove 移入「应用程序」文件夹后重试"
            )
        @unknown default:
            return TroveL10n.t(
                "login.status.disabled",
                fallback: "登录 macOS 时不自动启动"
            )
        }
    }

    private init() {
        refreshStatus()
    }

    func refreshStatus() {
        guard isBundleSupported else {
            status = .notFound
            return
        }
        let current = SMAppService.mainApp.status
        status = current
        if current == .enabled || current == .notRegistered {
            lastErrorMessage = nil
        }
    }

    @discardableResult
    func setEnabled(_ enabled: Bool) -> Bool {
        guard isBundleSupported else {
            status = .notFound
            lastErrorMessage = TroveL10n.t(
                "login.error.unbundled",
                fallback: "当前为非应用包运行环境，无法修改系统登录项"
            )
            return false
        }

        lastErrorMessage = nil
        do {
            if enabled {
                if SMAppService.mainApp.status != .enabled {
                    try SMAppService.mainApp.register()
                }
            } else {
                let current = SMAppService.mainApp.status
                if current == .enabled || current == .requiresApproval {
                    try SMAppService.mainApp.unregister()
                }
            }
            let updated = SMAppService.mainApp.status
            status = updated
            if enabled {
                return updated == .enabled || updated == .requiresApproval
            }
            return updated != .enabled
        } catch {
            status = SMAppService.mainApp.status
            let detail = error.localizedDescription
            lastErrorMessage = enabled
                ? TroveL10n.f(
                    "login.error.enable_failed",
                    fallback: "开启登录启动失败：%@（请将 Trove 移入「应用程序」目录，或在系统登录项中手动允许）",
                    detail
                )
                : TroveL10n.f(
                    "login.error.disable_failed",
                    fallback: "关闭登录启动失败：%@",
                    detail
                )
            TroveDiagnostics.shared.log(
                "SMAppService.mainApp setEnabled(\(enabled)) failed: \(detail)",
                level: .warning,
                category: .app
            )
            return false
        }
    }

    func openLoginItemsSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }
}
