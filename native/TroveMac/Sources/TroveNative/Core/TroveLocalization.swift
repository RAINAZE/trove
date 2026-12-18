import Foundation

/// CLT-compatible localization manager backed by standard `.lproj/Localizable.strings`
/// (zero Xcode `.xcstrings` dependency) with built-in bilingual fallback tables for unbundled CLI/test runs.
enum TroveLanguagePreference: String, CaseIterable, Identifiable, Codable, Sendable {
    case system = "system"
    case zhHans = "zh-Hans"
    case en = "en"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .system: return TroveL10n.t("settings.language.system", fallback: "跟随系统")
        case .zhHans: return "简体中文"
        case .en: return "English"
        }
    }
}

enum TroveL10n {
    private static let defaultsKey = "trove.l10n.languagePreference"
    private static let missingSentinel = "\u{0007}__TROVE_L10N_MISS__\u{0007}"

    private static let cacheLock = NSLock()
    private static var cachedPreference: TroveLanguagePreference?
    private static var cachedSystemLangCode: String?
    private static var cachedLangCode: String?
    private static var cachedBundle: Bundle?
    private static var cachedLocale: Locale?
    private static var localeObserverInstalled: Bool = false

    static var preference: TroveLanguagePreference {
        get {
            cacheLock.withLock {
                if let cached = cachedPreference {
                    return cached
                }
                let raw = UserDefaults.standard.string(forKey: defaultsKey) ?? "system"
                let parsed = TroveLanguagePreference(rawValue: raw) ?? .system
                cachedPreference = parsed
                return parsed
            }
        }
        set {
            let changed: Bool = cacheLock.withLock {
                let prev = cachedPreference
                cachedPreference = newValue
                cachedLangCode = nil
                cachedBundle = nil
                cachedLocale = nil
                return prev != newValue
            }
            if changed {
                UserDefaults.standard.set(newValue.rawValue, forKey: defaultsKey)
            }
        }
    }

    static func invalidateBundleCache() {
        cacheLock.withLock {
            cachedPreference = nil
            cachedSystemLangCode = nil
            cachedLangCode = nil
            cachedBundle = nil
            cachedLocale = nil
        }
    }

    private static func resolveContextLocked() -> (code: String, bundle: Bundle?, locale: Locale) {
        let pref: TroveLanguagePreference
        if let cached = cachedPreference {
            pref = cached
        } else {
            let raw = UserDefaults.standard.string(forKey: defaultsKey) ?? "system"
            let parsed = TroveLanguagePreference(rawValue: raw) ?? .system
            cachedPreference = parsed
            pref = parsed
        }

        let code: String
        switch pref {
        case .zhHans:
            code = "zh-Hans"
        case .en:
            code = "en"
        case .system:
            if !localeObserverInstalled {
                localeObserverInstalled = true
                NotificationCenter.default.addObserver(
                    forName: NSLocale.currentLocaleDidChangeNotification,
                    object: nil,
                    queue: nil
                ) { _ in
                    invalidateBundleCache()
                }
            }
            if let cached = cachedSystemLangCode {
                code = cached
            } else {
                let preferred = Locale.preferredLanguages.first?.lowercased() ?? "en"
                let resolved = preferred.hasPrefix("zh") ? "zh-Hans" : "en"
                cachedSystemLangCode = resolved
                code = resolved
            }
        }

        if cachedLangCode == code, let loc = cachedLocale {
            return (code, cachedBundle, loc)
        }
        cachedLangCode = code
        let bundle: Bundle?
        if let path = Bundle.main.path(forResource: code, ofType: "lproj"),
           let b = Bundle(path: path)
        {
            bundle = b
        } else if code == "zh-Hans",
                  let path = Bundle.main.path(forResource: "zh_CN", ofType: "lproj"),
                  let b = Bundle(path: path)
        {
            bundle = b
        } else {
            bundle = nil
        }
        let loc = Locale(identifier: code)
        cachedBundle = bundle
        cachedLocale = loc
        return (code, bundle, loc)
    }

    static var activeLanguageCode: String {
        cacheLock.withLock { resolveContextLocked().code }
    }

    static var isEnglish: Bool {
        activeLanguageCode == "en"
    }

    /// Looks up a localized string key from `.lproj/Localizable.strings`, falling back to built-in
    /// English/Chinese map when running unbundled (e.g., `TroveVerify` CLI) or to `fallback`.
    static func t(_ key: String, fallback: String) -> String {
        let (code, bundle, _) = cacheLock.withLock { resolveContextLocked() }
        if let bundle {
            let val = bundle.localizedString(forKey: key, value: missingSentinel, table: "Localizable")
            if val != missingSentinel {
                return val
            }
        }
        if code == "en", let enVal = builtInEnglish[key] {
            return enVal
        }
        if code != "en", let zhVal = builtInChinese[key] {
            return zhVal
        }
        return fallback
    }

    static func f(_ key: String, fallback: String, _ args: CVarArg...) -> String {
        let (code, bundle, locale) = cacheLock.withLock { resolveContextLocked() }
        let fmt: String
        if let bundle {
            let val = bundle.localizedString(forKey: key, value: missingSentinel, table: "Localizable")
            if val != missingSentinel {
                fmt = val
            } else if code == "en", let enVal = builtInEnglish[key] {
                fmt = enVal
            } else if code != "en", let zhVal = builtInChinese[key] {
                fmt = zhVal
            } else {
                fmt = fallback
            }
        } else if code == "en", let enVal = builtInEnglish[key] {
            fmt = enVal
        } else if code != "en", let zhVal = builtInChinese[key] {
            fmt = zhVal
        } else {
            fmt = fallback
        }
        return String(format: fmt, locale: locale, arguments: args)
    }

    // Unified core terminology accessors
    static var termManualRules: String { t("term.manual_rules", fallback: "手动规则集") }
    static var termSurvey: String { t("term.survey", fallback: "集中审视") }
    static var termQuickLook: String { t("term.quick_look", fallback: "快速查看") }
    static var termTagManager: String { t("term.tag_manager", fallback: "标签管理") }
    static var termCompare: String { t("term.compare", fallback: "双图对比") }
    static var termMoodboard: String { t("term.moodboard", fallback: "情绪板") }
    static var termShelf: String { t("term.shelf", fallback: "暂存架") }
    static var termInspector: String { t("term.inspector", fallback: "检查器") }

    // Compact built-in fallback tables for unbundled CLI/verify execution
    private static let builtInEnglish: [String: String] = [
        "app.safe_mode.banner": "Safe Mode Active — Auto-open skipped & background indexing paused",
        "app.safe_mode.exit": "Open Library Normally",
        "readonly.eagle": "Library is Read-Only (Eagle is using this .library): Library edits are paused; triage, stacks, people, and moodboards remain available.",
        "readonly.sync_conflict": "Sync Conflict Detected (Read-Only Protection): Conflicting database copies found. Open Conflict Recovery to merge or archive before editing.",
        "readonly.icloud_hydrating": "Downloading library index from iCloud Drive — preview-only until download completes.",
        "readonly.icloud_soft_lease": "\"%@\" is currently editing this iCloud library (Read-Only Protection): Wait for the other Mac to close or click \"Take Over Editing\" to continue.",
        "readonly.inplace_offline": "In-Place Folder Offline (Read-Only Preview): Source disk or directory is unavailable. Reconnect the volume and recheck to resume edits.",
        "readonly.permission": "Library is Read-Only (Insufficient Permissions): Disk or catalog lacks write access. Check macOS permissions and recheck.",
        "readonly.generic": "Library is currently in Read-Only mode.",
        "banner.sync_conflict.title": "Cloud Sync Conflict — Read-Only Protection",
        "banner.cloud_sync.title": "Cloud-Synced Folder Detected",
        "banner.cloud_sync.enable_safe": "Enable Sync-Safe",
        "banner.icloud_hydrating.title": "Downloading library index from iCloud…",
        "banner.icloud_lease.title": "%@ is editing — Read-Only Protection",
        "settings.tab.general": "General",
        "settings.tab.browsing": "Browsing",
        "settings.tab.intelligence": "Intelligence",
        "settings.tab.ingest": "Capture & Watch",
        "settings.tab.mcp": "MCP & Agents",
        "settings.tab.sync": "iCloud & Sync",
        "settings.group.workspace": "Workspace",
        "settings.group.connections": "Connections & Sync",
        "settings.search.placeholder": "Search Settings…",
        "settings.search.empty": "No matching settings",
        "settings.window.title": "Settings",
        "settings.subtitle.general": "Appearance, language, active library & diagnostics",
        "settings.subtitle.browsing": "Canvas layout, preview triggers, HDR color & GPU cache",
        "settings.subtitle.intelligence": "On-device semantic search, thermal scheduling & local VLM",
        "settings.subtitle.ingest": "127.0.0.1 browser extension capture & watch folders",
        "settings.subtitle.mcp": "AI client setup, access policy & privacy firewall",
        "settings.subtitle.sync": "iCloud Drive Sync-Safe, on-demand storage & preferences",
        "menu.mcp_settings": "MCP & AI Agent Settings…",
        "icloud.scope.cloud_only": "Cloud Only",
        "icloud.action.download_original": "Download Original",
        "icloud.action.keep_downloaded": "Keep Downloaded",
        "icloud.action.remove_download": "Remove Download (Free Space)",
        "icloud.action.move_to_icloud": "Move Library to iCloud Drive…",
        "icloud.action.move_to_local": "Move Library to Local Disk…",
        "icloud.action.resolve_conflict": "Inspect & Resolve Conflicts…",
        "icloud.action.take_over_lease": "Take Over Editing",
        "icloud.action.sync_settings": "iCloud & Sync Settings…",
        "icloud.status.synced": "iCloud Synced",
        "icloud.status.paused": "Sync Paused",
        "icloud.status.local": "Local Library",
        "icloud.badge.toggle": "Cloud Status Badge",
        "term.manual_rules": "Manual Rule Sets",
        "term.survey": "Focused Survey",
        "term.quick_look": "Quick Look",
        "term.tag_manager": "Tag Manager",
        "term.compare": "Compare",
        "term.moodboard": "Moodboard",
        "term.shelf": "Shelf",
        "term.inspector": "Inspector",
        "term.trash": "Trash",
        "term.hidden_assets": "Hidden Assets",
        "term.restore_trash": "Restore from Trash",
        "term.restore_hidden": "Restore Hidden Assets",
        "term.move_to_trash": "Move to Trash",
        "term.hide_from_trove_immediate": "Hide from Trove",
        "term.hide_or_trash": "Hide or Move to Trash…",
        "term.move_to_system_trash_ellipsis": "Move to macOS Trash…",
        "term.empty_trash": "Empty Trash…",
        "menu.export_diagnostics": "Export Redacted Diagnostics…",
        "menu.new_window": "New Window",
        "menu.detach_stage": "Detach Lightbox / Compare / Moodboard Window",
        "menu.menubar_keep_running": "Keep Capture Assistant in Menu Bar",
        "menu.menubar_open_main": "Open Trove Window",
        "menu.menubar_paste_import": "Quick Paste into Library",
        "menu.menubar_quit": "Quit Trove",
        "settings.language": "Interface Language",
        "settings.language.system": "Follow System",
        "settings.menubar_resident": "Minimize to Menu Bar on Window Close",
        "settings.open_action.section": "Preview & Open Actions",
        "settings.open_action.trigger_space": "Spacebar",
        "settings.open_action.trigger_enter": "Return / Enter",
        "settings.open_action.trigger_double_click": "Double-Click Asset",
        "settings.open_action.lightbox": "Trove Built-in Lightbox",
        "settings.open_action.quick_look": "System Quick Look",
        "settings.open_action.default_app": "System Default App",
        "settings.open_action.reveal_finder": "Reveal in Finder",
        "settings.open_action.none": "Do Nothing",
        "settings.open_action.reset_defaults": "Reset Defaults (All Built-in Lightbox)",
        "settings.open_action.footer": "All triggers default to Trove Built-in Lightbox. Press ⌥Space or ⌘Y anytime for System Quick Look. In the audio waveform list and media Lightbox, Space still controls playback.",
        "menu.open_default_app": "Open with Default App",
        "toast.no_local_file_for_action": "This asset has no local file on disk",
    ]

    private static let builtInChinese: [String: String] = [
        "app.safe_mode.banner": "安全模式已启用 — 已跳过自动打开异常库并暂停后台索引",
        "app.safe_mode.exit": "正常打开资源库",
        "readonly.eagle": "资源库当前为只读模式（Eagle 正在占用）：仅图库写入暂停，审片、叠放、人物与情绪板仍可用",
        "readonly.sync_conflict": "检测到云同步冲突副本（已进入只读保护态）：请先在冲突恢复窗口合并或归档冲突文件后再写入，以防覆盖数据",
        "readonly.icloud_hydrating": "正在从 iCloud Drive 下载资源库索引，下载完成前暂为只读预览态",
        "readonly.icloud_soft_lease": "「%@」当前正在编辑此 iCloud 资源库（已自动进入只读保护）：待对方关闭或点按「接管写入」后再修改",
        "readonly.inplace_offline": "原位根目录当前离线（只读预览态）：外置磁盘或目录不可达，重新挂载并点按重检即可恢复写入",
        "readonly.permission": "资源库当前为只读模式（磁盘或目录权限不足）：请检查 macOS 文件夹读写权限后重试",
        "readonly.generic": "资源库当前为只读模式，写入操作已暂停",
        "banner.sync_conflict.title": "检测到云同步冲突 — 已只读保护",
        "banner.cloud_sync.title": "检测到云同步盘目录",
        "banner.cloud_sync.enable_safe": "启用云同步安全模式",
        "banner.icloud_hydrating.title": "正在从 iCloud 获取资源库索引…",
        "banner.icloud_lease.title": "%@ 正在编辑 — 只读保护",
        "settings.tab.general": "通用",
        "settings.tab.browsing": "浏览与画布",
        "settings.tab.intelligence": "本地智能",
        "settings.tab.ingest": "采集与监控",
        "settings.tab.mcp": "MCP 服务",
        "settings.tab.sync": "iCloud 同步",
        "settings.group.workspace": "工作区",
        "settings.group.connections": "连接与同步",
        "settings.search.placeholder": "搜索设置…",
        "settings.search.empty": "未找到匹配的设置项",
        "settings.window.title": "设置",
        "settings.subtitle.general": "外观、语言、资源库与诊断工具",
        "settings.subtitle.browsing": "画布布局、预览打开方式、HDR 色彩与显存缓存",
        "settings.subtitle.intelligence": "端侧语义搜索、热控调度与本机 VLM 引擎",
        "settings.subtitle.ingest": "127.0.0.1 浏览器扩展采集服务与自动监控目录",
        "settings.subtitle.mcp": "AI 客户端一键接入、读写权限与隐私防火墙",
        "settings.subtitle.sync": "iCloud Drive 安全同步、按需下载与跨机偏好",
        "menu.mcp_settings": "MCP 与 AI 接入设置…",
        "icloud.scope.cloud_only": "仅云端",
        "icloud.action.download_original": "下载原文件",
        "icloud.action.keep_downloaded": "保留本地副本",
        "icloud.action.remove_download": "移除本地下载（释放空间）",
        "icloud.action.move_to_icloud": "移至 iCloud Drive…",
        "icloud.action.move_to_local": "移回本地磁盘…",
        "icloud.action.resolve_conflict": "检视并解决冲突…",
        "icloud.action.take_over_lease": "接管写入",
        "icloud.action.sync_settings": "iCloud 与同步设置…",
        "icloud.status.synced": "iCloud 已同步",
        "icloud.status.paused": "同步已暂停",
        "icloud.status.local": "本地资源库",
        "icloud.badge.toggle": "云端状态角标",
        "term.manual_rules": "手动规则集",
        "term.survey": "集中审视",
        "term.quick_look": "快速查看",
        "term.tag_manager": "标签管理",
        "term.compare": "双图对比",
        "term.moodboard": "情绪板",
        "term.shelf": "暂存架",
        "term.inspector": "检查器",
        "term.trash": "废纸篓",
        "term.hidden_assets": "已隐藏素材",
        "term.restore_trash": "从废纸篓还原",
        "term.restore_hidden": "还原已隐藏素材",
        "term.move_to_trash": "移到废纸篓",
        "term.hide_from_trove_immediate": "从 Trove 隐藏",
        "term.hide_or_trash": "隐藏或移到废纸篓…",
        "term.move_to_system_trash_ellipsis": "移至 macOS 系统废纸篓…",
        "term.empty_trash": "清空废纸篓…",
        "menu.export_diagnostics": "导出脱敏诊断包…",
        "menu.new_window": "新建窗口",
        "menu.detach_stage": "在独立副窗打开灯箱 / 对比 / 情绪板",
        "menu.menubar_keep_running": "菜单栏常驻采集助手",
        "menu.menubar_open_main": "打开 Trove 主窗口",
        "menu.menubar_paste_import": "快捷粘贴入库",
        "menu.menubar_quit": "退出 Trove",
        "settings.language": "界面语言",
        "settings.language.system": "跟随系统",
        "settings.menubar_resident": "关闭主窗时最小化至菜单栏常驻",
        "settings.open_action.section": "预览与打开方式",
        "settings.open_action.trigger_space": "空格键（Space）",
        "settings.open_action.trigger_enter": "回车键（Enter）",
        "settings.open_action.trigger_double_click": "双击素材",
        "settings.open_action.lightbox": "Trove 内置灯箱",
        "settings.open_action.quick_look": "系统快速查看 (Quick Look)",
        "settings.open_action.default_app": "系统默认应用",
        "settings.open_action.reveal_finder": "在 Finder 中显示",
        "settings.open_action.none": "无操作",
        "settings.open_action.reset_defaults": "恢复默认（全部内置灯箱）",
        "settings.open_action.footer": "默认全部使用 Trove 内置灯箱；随时可用 ⌥Space 或 ⌘Y 调出系统快速查看（Quick Look）。在音频波形列表与音视频灯箱中，空格键仍优先用于播放/暂停。",
        "menu.open_default_app": "用默认应用打开",
        "toast.no_local_file_for_action": "当前素材没有对应的本地文件",
    ]
}
