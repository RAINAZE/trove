import AppKit
import Foundation

enum AppearanceMode: String, CaseIterable, Identifiable {
    case system
    case light
    case dark

    var id: String { rawValue }

    var label: String {
        switch self {
        case .system: return TroveL10n.t("model.appearance.system", fallback: "跟随系统")
        case .light: return TroveL10n.t("model.appearance.light", fallback: "浅色")
        case .dark: return TroveL10n.t("model.appearance.dark", fallback: "深色")
        }
    }

    var preferredNSAppearance: NSAppearance? {
        switch self {
        case .system: return nil
        case .light: return NSAppearance(named: .aqua)
        case .dark: return NSAppearance(named: .darkAqua)
        }
    }
}

struct RecentLibraryEntry: Codable, Identifiable, Equatable, Hashable, Sendable {
    var id: String { path }
    let path: String
    var name: String
    var itemCount: Int
    var lastOpened: Double
    var kind: LibraryKind?
    var isPinned: Bool?
    var sourceProvider: String?
    var libraryId: String?
    var cloudProvider: String?

    init(
        path: String,
        name: String,
        itemCount: Int,
        lastOpened: Double,
        kind: LibraryKind? = nil,
        isPinned: Bool? = nil,
        sourceProvider: String? = nil,
        libraryId: String? = nil,
        cloudProvider: String? = nil
    ) {
        self.path = path
        self.name = name
        self.itemCount = itemCount
        self.lastOpened = lastOpened
        self.kind = kind
        self.isPinned = isPinned
        self.sourceProvider = sourceProvider
        self.libraryId = libraryId
        self.cloudProvider = cloudProvider
    }

    var pinned: Bool { isPinned ?? false }

    var isApplePhotos: Bool {
        sourceProvider == ApplePhotosURI.sourceProviderKey
            || Self.isApplePhotosMountPath(path)
    }

    var resolvedKind: LibraryKind {
        if let kind { return kind }
        if isApplePhotos { return .inPlaceFolder }
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        if ext == "trovelib" { return .troveManaged }
        if ext == "library" { return .eagleLegacy }
        return .inPlaceFolder
    }

    /// Side-effect-free check against `STATE_DIR/apple-photos/system-photos-library`
    /// without invoking `TrovePaths.applePhotosMountRoot()` (which creates directories on disk).
    static func isApplePhotosMountPath(_ rawPath: String) -> Bool {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let sentinelURL = TrovePaths.stateRoot()
            .appendingPathComponent("apple-photos/system-photos-library", isDirectory: true)
            .standardizedFileURL
        let candidateURL = URL(fileURLWithPath: trimmed).standardizedFileURL
        let sentinelStd = stripTrailingSlash(sentinelURL.path).precomposedStringWithCanonicalMapping
        let candidateStd = stripTrailingSlash(candidateURL.path).precomposedStringWithCanonicalMapping
        if candidateStd == sentinelStd {
            return true
        }
        let sentinelRes = stripTrailingSlash(sentinelURL.resolvingSymlinksInPath().path).precomposedStringWithCanonicalMapping
        let candidateRes = stripTrailingSlash(candidateURL.resolvingSymlinksInPath().path).precomposedStringWithCanonicalMapping
        return candidateRes == sentinelRes
    }

    private static func stripTrailingSlash(_ p: String) -> String {
        (p.count > 1 && p.hasSuffix("/")) ? String(p.dropLast()) : p
    }
}

// MARK: - Settings & Library Setup

enum SettingsGroup: String, CaseIterable, Identifiable, Sendable {
    case workspace
    case connections

    var id: String { rawValue }

    var title: String {
        switch self {
        case .workspace:
            return TroveL10n.t("settings.group.workspace", fallback: "工作区")
        case .connections:
            return TroveL10n.t("settings.group.connections", fallback: "连接与同步")
        }
    }
}

enum SettingsTab: String, Hashable, CaseIterable, Identifiable, Sendable {
    case general
    case browsing
    case intelligence
    case ingest
    case mcp
    case sync

    var id: String { rawValue }

    var group: SettingsGroup {
        switch self {
        case .general, .browsing, .intelligence:
            return .workspace
        case .ingest, .mcp, .sync:
            return .connections
        }
    }

    var title: String {
        switch self {
        case .general:
            return TroveL10n.t("settings.tab.general", fallback: "通用")
        case .browsing:
            return TroveL10n.t("settings.tab.browsing", fallback: "浏览与画布")
        case .intelligence:
            return TroveL10n.t("settings.tab.intelligence", fallback: "本地智能")
        case .ingest:
            return TroveL10n.t("settings.tab.ingest", fallback: "采集与监控")
        case .mcp:
            return TroveL10n.t("settings.tab.mcp", fallback: "MCP 服务")
        case .sync:
            return TroveL10n.t("settings.tab.sync", fallback: "iCloud 同步")
        }
    }

    var sfSymbol: String {
        switch self {
        case .general: return "gearshape"
        case .browsing: return "square.grid.2x2"
        case .intelligence: return "sparkles"
        case .ingest: return "tray.and.arrow.down"
        case .mcp: return "terminal"
        case .sync: return "icloud"
        }
    }

    var subtitle: String {
        switch self {
        case .general:
            return TroveL10n.t("settings.subtitle.general", fallback: "外观、语言、资源库与诊断工具")
        case .browsing:
            return TroveL10n.t("settings.subtitle.browsing", fallback: "画布布局、预览打开方式、HDR 色彩与显存缓存")
        case .intelligence:
            return TroveL10n.t("settings.subtitle.intelligence", fallback: "端侧语义搜索、热控调度与本机 VLM 引擎")
        case .ingest:
            return TroveL10n.t("settings.subtitle.ingest", fallback: "127.0.0.1 浏览器扩展采集服务与自动监控目录")
        case .mcp:
            return TroveL10n.t("settings.subtitle.mcp", fallback: "AI 客户端一键接入、读写权限与隐私防火墙")
        case .sync:
            return TroveL10n.t("settings.subtitle.sync", fallback: "iCloud Drive 安全同步、按需下载与跨机偏好")
        }
    }

    var searchKeywords: String {
        switch self {
        case .general:
            return "通用 general 外观 appearance 图标 icon logo 徽标 碧玺 翠绿 祖母绿 翡翠 琉璃 靛蓝 曜石 emerald tourmaline 深色 浅色 dark light 语言 language 中文 english 菜单栏 menubar 常驻 隐私 privacy 老板键 boss shield 遮罩 私密 vault 自动锁定 autolock spotlight 聚焦 cli 命令行 trove update 更新 login 登录 启动 apple photos 照片 色彩 外部编辑 external edit 版本 onboarding 引导 欢迎 资源库 library 路径 path 迁移 migrate 挂载 直连 mount 原位 inplace 隐藏 hide 删除 delete 废纸篓 trash 确认 confirm 弹窗 落盘 inbox 目录 xmp sidecar 诊断 diagnostics"
        case .browsing:
            return "浏览 browsing 画布 canvas 网格 grid 瀑布流 masonry 列表 list 标题 caption 尺寸 大小 预览 preview 打开 open 空格 space 回车 enter return 双击 double click quicklook 快速查看 默认应用 视频悬停 skimming 实播 live playback 音频 audio 动效 animation haptics 触感 触控板 trackpad hdr edr 灯箱 lightbox 背景 缓存 cache gpu 显存 纹理 快捷键 shortcuts 键盘 keyboard"
        case .intelligence:
            return "智能 intelligence ai 本地模型 model studio 智能中心 进度 下载 download 视觉 语义 semantic 匹配 灵敏度 下载源 镜像 mirror 热控 thermal 低电量 并发 增量入队 ocr 人脸 face 审片 culling vlm ollama lmstudio coreml fastvlm shadow tags 扩展标签"
        case .ingest:
            return "采集 ingest 监控 watch 浏览器扩展 extension chrome arc edge 端口 port 8770 127.0.0.1 配对码 pin 配对 pair token raycast 快捷指令 shortcuts 自动化 automation url trove:// services 服务 原图 放大 rules 归档 文件夹 folder 自动标签 复制 移动"
        case .mcp:
            return "mcp agent ai 接入 claude desktop cursor claude code codex windsurf vscode antigravity raycast stdio json toml rpc 只读 写入 allow-write propose 提案 审批 ocap toolset 工具集 allow-root 白名单 同步 sync 隐私防火墙 privacy 隐身 隔离 配置文件 备份 backup 移除 remove 卸载 测试 test 权限 tcc eperm 离线 offline"
        case .sync:
            return "云同步 icloud sync drive 账户 sync-safe delete 日志 移至 移回 move 多机 租约 lease 冲突 conflict 优化储存空间 按需下载 hydrate evict 排除备份 backup kvs 偏好 导出 导入 诊断 logs 记录"
        }
    }

    func matches(query: String) -> Bool {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return true }
        let haystack = "\(title.lowercased()) \(searchKeywords.lowercased())"
        return q.split(separator: " ").allSatisfy { haystack.contains($0) }
    }
}

/// Structured dynamic reason explaining why the active library is currently read-only.
enum ReadOnlyReason: Equatable, Hashable, Sendable {
    case syncConflict
    case icloudIndexHydrating
    case icloudSoftLease(hostName: String)
    case networkVolumeOffline(serverName: String?)
    case trovelibOnNetworkVolumeForbidden
    case inPlaceOffline
    case eagleLocked
    case permissionDenied

    var supportsNetworkReconnect: Bool {
        if case .networkVolumeOffline = self { return true }
        return false
    }

    var networkReconnectActionTitle: String? {
        if case .networkVolumeOffline = self {
            return TroveL10n.t("netvol.action.reconnect", fallback: "重新连接网络卷")
        }
        return nil
    }

    var localizedMessage: String {
        switch self {
        case .syncConflict:
            return TroveL10n.t(
                "readonly.sync_conflict",
                fallback: "检测到云同步冲突副本（已进入只读保护态）：请先在冲突恢复窗口合并或归档冲突文件后再写入，以防覆盖数据"
            )
        case .icloudIndexHydrating:
            return TroveL10n.t(
                "readonly.icloud_hydrating",
                fallback: "正在从 iCloud Drive 下载资源库索引，下载完成前暂为只读预览态"
            )
        case .icloudSoftLease(let hostName):
            let host = hostName.isEmpty ? TroveL10n.t("readonly.another_mac", fallback: "另一台 Mac") : hostName
            return TroveL10n.f(
                "readonly.icloud_soft_lease",
                fallback: "「%@」当前正在编辑此 iCloud 资源库（已自动进入只读保护）：待对方关闭或点按「接管写入」后再修改",
                host
            )
        case .networkVolumeOffline(let serverName):
            let trimmed = serverName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !trimmed.isEmpty {
                return TroveL10n.f(
                    "readonly.network_volume_offline_server",
                    fallback: "网络卷「%@」当前已断开（只读预览态）：本地索引仍可浏览，点按「重新连接网络卷」恢复挂载与写入",
                    trimmed
                )
            }
            return TroveL10n.t(
                "readonly.network_volume_offline",
                fallback: "网络卷当前已断开（只读预览态）：本地索引仍可浏览，点按「重新连接网络卷」恢复挂载与写入"
            )
        case .trovelibOnNetworkVolumeForbidden:
            return TroveL10n.t(
                "readonly.trovelib_on_network_forbidden",
                fallback: "网络卷上的 .trovelib 原生库已强制进入只读保护：SMB/NFS 并发锁可能导致 SQLite 损坏，请改用「原位挂载」或移至本机磁盘"
            )
        case .inPlaceOffline:
            return TroveL10n.t(
                "readonly.inplace_offline",
                fallback: "原位根目录当前离线（只读预览态）：外置磁盘或目录不可达，重新挂载并点按重检即可恢复写入"
            )
        case .eagleLocked:
            return TroveL10n.t(
                "readonly.eagle",
                fallback: "资源库当前为只读模式（Eagle 正在占用）：仅图库写入暂停，审片、叠放、人物与情绪板仍可用"
            )
        case .permissionDenied:
            return TroveL10n.t(
                "readonly.permission",
                fallback: "资源库当前为只读模式（磁盘或目录权限不足）：请检查 macOS 文件夹读写权限后重试"
            )
        }
    }

    var shortBannerTitle: String {
        switch self {
        case .syncConflict:
            return TroveL10n.t("banner.sync_conflict.title", fallback: "检测到云同步冲突 — 已只读保护")
        case .icloudIndexHydrating:
            return TroveL10n.t("banner.icloud_hydrating.title", fallback: "正在从 iCloud 获取资源库索引…")
        case .icloudSoftLease(let hostName):
            let host = hostName.isEmpty ? TroveL10n.t("readonly.another_mac", fallback: "另一台 Mac") : hostName
            return TroveL10n.f("banner.icloud_lease.title", fallback: "%@ 正在编辑 — 只读保护", host)
        case .networkVolumeOffline(let serverName):
            let trimmed = serverName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !trimmed.isEmpty {
                return TroveL10n.f("banner.network_offline.title_server", fallback: "网络卷 %@ 已断开 — 只读预览", trimmed)
            }
            return TroveL10n.t("banner.network_offline.title", fallback: "网络卷已断开 — 只读预览")
        case .trovelibOnNetworkVolumeForbidden:
            return TroveL10n.t("banner.trovelib_network_ro.title", fallback: "网络卷 .trovelib 只读保护")
        case .inPlaceOffline:
            return TroveL10n.t("banner.offline.title", fallback: "原位目录离线 — 只读预览")
        case .eagleLocked:
            return TroveL10n.t("banner.eagle.title", fallback: "Eagle 正在占用 — 只读模式")
        case .permissionDenied:
            return TroveL10n.t("readonly.generic", fallback: "资源库当前为只读模式")
        }
    }
}

/// User-configurable network volume optimization profile persisted via `storage.set_net_profile`.
enum NetworkVolumeProfileMode: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case auto = "auto"
    case on = "on"
    case off = "off"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .auto: return TroveL10n.t("netvol.profile.auto", fallback: "自动")
        case .on: return TroveL10n.t("netvol.profile.on", fallback: "始终开启")
        case .off: return TroveL10n.t("netvol.profile.off", fallback: "关闭")
        }
    }

    var shortDescription: String {
        switch self {
        case .auto:
            return TroveL10n.t("netvol.profile.auto_desc", fallback: "自动识别 SMB/NFS/NAS 网络挂载并启用低 RTT 对账与定时轮询。")
        case .on:
            return TroveL10n.t("netvol.profile.on_desc", fallback: "强制按网络卷策略对账（适用于部分 FUSE/虚拟盘或远程挂载）。")
        case .off:
            return TroveL10n.t("netvol.profile.off_desc", fallback: "停用网络卷优化与轮询，仅按常规本地磁盘处理。")
        }
    }

    static func fromWireString(_ raw: String?) -> NetworkVolumeProfileMode {
        guard let low = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !low.isEmpty
        else { return .auto }
        return NetworkVolumeProfileMode(rawValue: low) ?? .auto
    }
}

enum LibraryKind: String, Codable, Hashable, Equatable, Sendable {
    case troveManaged = "trove_managed"
    case inPlaceFolder = "in_place"
    case eagleLegacy = "eagle_legacy"

    var badgeLabel: String {
        switch self {
        case .troveManaged: return TroveL10n.t("model.lib_kind.managed_badge", fallback: "原生库")
        case .inPlaceFolder: return TroveL10n.t("model.lib_kind.inplace_badge", fallback: "原位")
        case .eagleLegacy: return "Eagle"
        }
    }

    var displayName: String {
        switch self {
        case .troveManaged: return TroveL10n.t("model.lib_kind.managed_name", fallback: "Trove 原生库 (.trovelib)")
        case .inPlaceFolder: return TroveL10n.t("model.lib_kind.inplace_name", fallback: "本地文件夹 (原位)")
        case .eagleLegacy: return TroveL10n.t("model.lib_kind.eagle_name", fallback: "Eagle 兼容库 (.library)")
        }
    }

    var sfSymbol: String {
        switch self {
        case .troveManaged: return "archivebox.fill"
        case .inPlaceFolder: return "folder.badge.gearshape"
        case .eagleLegacy: return "tray.full"
        }
    }

    static func fromWireString(_ raw: String?) -> LibraryKind? {
        guard let low = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !low.isEmpty
        else { return nil }
        switch low {
        case "trove_managed", "managed", "managed_v1", "trovelib":
            return .troveManaged
        case "in_place", "inplace", "in_place_folder":
            return .inPlaceFolder
        case "eagle_legacy", "eagle", "eagle_library":
            return .eagleLegacy
        default:
            return LibraryKind(rawValue: low)
        }
    }
}

enum XmpSidecarMode: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case off = "off"
    case read = "read"
    case readwrite = "readwrite"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .off: return TroveL10n.t("model.xmp.off", fallback: "关闭")
        case .read: return TroveL10n.t("model.xmp.read", fallback: "仅读取")
        case .readwrite: return TroveL10n.t("model.xmp.readwrite", fallback: "读写同步")
        }
    }

    var shortDescription: String {
        switch self {
        case .off:
            return TroveL10n.t("model.xmp.off_desc", fallback: "不读写 .xmp 旁车文件，保持原位文件夹绝对零新增文件。")
        case .read:
            return TroveL10n.t("model.xmp.read_desc", fallback: "扫描对账时自动读取 Lightroom Classic / Adobe Bridge 生成的 .xmp 评分、标签与注释。")
        case .readwrite:
            return TroveL10n.t("model.xmp.readwrite_desc", fallback: "读取外部 .xmp 并在修改评分、标签或注释时原子同步写出 .xmp，与 Lightroom Classic / Adobe Bridge 双向互通。")
        }
    }

    static func fromWireString(_ raw: String?) -> XmpSidecarMode {
        guard let low = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !low.isEmpty
        else { return .off }
        switch low {
        case "read", "ro", "read_only":
            return .read
        case "readwrite", "rw", "read_write":
            return .readwrite
        default:
            return XmpSidecarMode(rawValue: low) ?? .off
        }
    }
}

enum LibrarySetupWizardMode: Identifiable, Hashable, Equatable, Sendable {
    case create
    case migrate(preselectedSource: String? = nil)
    case mountInPlace
    case mountApplePhotos

    var id: String {
        switch self {
        case .create:
            return "create"
        case .migrate(let src):
            return "migrate:\(src ?? "")"
        case .mountInPlace:
            return "mountInPlace"
        case .mountApplePhotos:
            return "mountApplePhotos"
        }
    }
}

enum LibraryOperationError: LocalizedError, Equatable, Sendable {
    case invalidName(String)
    case destinationAlreadyExists(String)
    case creationFailed(String)
    case forbiddenSystemDirectory(String)
    case mountFailed(String)
    case systemTrashUnavailable(String)

    var errorDescription: String? {
        switch self {
        case .invalidName(let msg):
            return msg
        case .destinationAlreadyExists(let path):
            return TroveL10n.f("model.err.dest_exists", fallback: "目标位置已存在同名资源库：%@", URL(fileURLWithPath: path).lastPathComponent)
        case .creationFailed(let msg):
            return msg
        case .forbiddenSystemDirectory(let msg):
            return msg
        case .mountFailed(let msg):
            return msg
        case .systemTrashUnavailable(let msg):
            return msg
        }
    }
}

struct InPlaceMountOptions: Equatable, Sendable {
    var name: String?
    var ignoreGlobs: [String]
    var fullScan: Bool

    static let defaultIgnoreGlobs: [String] = [
        ".git",
        "node_modules",
        "target",
        ".DS_Store",
        ".*",
    ]

    init(
        name: String? = nil,
        ignoreGlobs: [String] = Self.defaultIgnoreGlobs,
        fullScan: Bool = true
    ) {
        self.name = name
        self.ignoreGlobs = ignoreGlobs
        self.fullScan = fullScan
    }

    func toJSONObject() -> [String: Any] {
        var obj: [String: Any] = [
            "ignoreGlobs": ignoreGlobs,
            "initialScan": fullScan,
        ]
        if let name, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            obj["name"] = name.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return obj
    }
}

enum InPlaceMountPathValidation: Equatable, Sendable {
    case valid(normalizedPath: String)
    case forbiddenSystemDirectory(String)
    case existingLibrary(kind: LibraryKind, path: String)
    case invalid(String)
}

struct InPlaceMountResult: Equatable, Sendable {
    let path: String
    let libraryKey: String
    let name: String
    let itemCount: Int
    let folderCount: Int
    let elapsedMs: Double
    let offlineReadOnly: Bool
}

struct InPlaceReconcileReport: Equatable, Sendable {
    let scanned: Int
    let added: Int
    let updated: Int
    let moved: Int
    let missing: Int
    let restored: Int
    let removed: Int
    let skippedIgnored: Int
    let elapsedMs: Double
    let offlineReadOnly: Bool

    init(
        scanned: Int = 0,
        added: Int = 0,
        updated: Int = 0,
        moved: Int = 0,
        missing: Int = 0,
        restored: Int = 0,
        removed: Int = 0,
        skippedIgnored: Int = 0,
        elapsedMs: Double = 0,
        offlineReadOnly: Bool = false
    ) {
        self.scanned = scanned
        self.added = added
        self.updated = updated
        self.moved = moved
        self.missing = missing
        self.restored = restored
        self.removed = removed
        self.skippedIgnored = skippedIgnored
        self.elapsedMs = elapsedMs
        self.offlineReadOnly = offlineReadOnly
    }

    init(dict: [String: Any]) {
        let d = FFIJSON.unwrapData(dict)
        let rep = FFIJSON.dict(d, "report") ?? d
        let addedVal = FFIJSON.int(rep, "added", "inserted", "newAssets", "new_assets")
            ?? FFIJSON.int(d, "added", "inserted", "newAssets", "new_assets") ?? 0
        let updatedVal = FFIJSON.int(rep, "updated", "modified", "reindexed")
            ?? FFIJSON.int(d, "updated", "modified", "reindexed") ?? 0
        let movedVal = FFIJSON.int(rep, "moved", "relocated", "renamed")
            ?? FFIJSON.int(d, "moved", "relocated", "renamed") ?? 0
        let relinkedVal = FFIJSON.int(rep, "relinked", "restored", "reconnected")
            ?? FFIJSON.int(d, "relinked", "restored", "reconnected") ?? 0
        let unchangedVal = FFIJSON.int(rep, "unchanged") ?? FFIJSON.int(d, "unchanged") ?? 0
        let explicitScanned = FFIJSON.int(rep, "scanned", "scannedFiles", "scanned_files", "totalScanned", "total_scanned")
            ?? FFIJSON.int(d, "scanned", "scannedFiles", "scanned_files", "totalScanned", "total_scanned") ?? 0
        self.scanned = explicitScanned > 0 ? explicitScanned : (addedVal + updatedVal + movedVal + relinkedVal + unchangedVal)
        self.added = addedVal
        self.updated = updatedVal
        self.moved = movedVal
        self.missing = FFIJSON.int(rep, "missing", "markedMissing", "marked_missing")
            ?? FFIJSON.int(d, "missing", "markedMissing", "marked_missing") ?? 0
        self.restored = relinkedVal
        self.removed = FFIJSON.int(rep, "removed", "deleted", "pruned")
            ?? FFIJSON.int(d, "removed", "deleted", "pruned") ?? 0
        self.skippedIgnored = FFIJSON.int(rep, "skippedIgnored", "skipped_ignored", "ignored", "skipped")
            ?? FFIJSON.int(d, "skippedIgnored", "skipped_ignored", "ignored", "skipped") ?? 0
        self.elapsedMs = FFIJSON.double(rep, "elapsedMs", "elapsed_ms", "durationMs", "duration_ms")
            ?? FFIJSON.double(d, "elapsedMs", "elapsed_ms", "durationMs", "duration_ms") ?? 0
        self.offlineReadOnly = FFIJSON.bool(rep, "offline", "offlineReadOnly", "offline_read_only")
            ?? FFIJSON.bool(d, "offline", "offlineReadOnly", "offline_read_only") ?? false
    }
}

struct InPlaceDeleteItem: Identifiable, Equatable, Hashable, Sendable {
    let id: String
    let itemIdx: UInt32
    let name: String
    let diskPath: String?
}

struct PendingInPlaceIngestDestination: Identifiable, Equatable, Sendable {
    let id: UUID
    let reason: String
    let rootPath: String
    let suggestedSubdirName: String
    let availablePhysicalFolders: [FlatFolderItem]

    init(
        id: UUID = UUID(),
        reason: String,
        rootPath: String,
        suggestedSubdirName: String = "Trove Inbox",
        availablePhysicalFolders: [FlatFolderItem]
    ) {
        self.id = id
        self.reason = reason
        self.rootPath = rootPath
        self.suggestedSubdirName = suggestedSubdirName
        self.availablePhysicalFolders = availablePhysicalFolders
    }
}

struct LibraryProbeResult: Equatable, Sendable {
    let path: String
    let exists: Bool
    let kind: LibraryKind?
    let rawLibraryKind: String
    let libraryId: String?
    let name: String?
    let formatVersion: Int?
    let syncSafeMode: Bool?
    let hasSyncConflict: Bool
    let conflictFiles: [String]
    let catalogPath: String?
    let itemCount: Int?
    let folderCount: Int?
    let tagCount: Int?
    var cloudProvider: String?
    var isCatalogDataless: Bool
    var storeSuspended: Bool
    var dataVersion: UInt64
    var lastWriterDevice: String?
    var lastWriterHost: String?
    var lastWriterTsMs: Int64?
    let writable: Bool
    let isCloudSyncedPath: Bool
    let xmpMode: String?
    let sourceProvider: String?

    init(
        path: String,
        exists: Bool,
        kind: LibraryKind?,
        rawLibraryKind: String,
        libraryId: String?,
        name: String?,
        formatVersion: Int?,
        syncSafeMode: Bool?,
        hasSyncConflict: Bool,
        conflictFiles: [String],
        catalogPath: String?,
        itemCount: Int?,
        folderCount: Int?,
        tagCount: Int?,
        cloudProvider: String? = nil,
        isCatalogDataless: Bool = false,
        storeSuspended: Bool = false,
        dataVersion: UInt64 = 0,
        lastWriterDevice: String? = nil,
        lastWriterHost: String? = nil,
        lastWriterTsMs: Int64? = nil,
        writable: Bool = true,
        isCloudSyncedPath: Bool = false,
        xmpMode: String? = nil,
        sourceProvider: String? = nil
    ) {
        self.path = path
        self.exists = exists
        self.kind = kind
        self.rawLibraryKind = rawLibraryKind
        self.libraryId = libraryId
        self.name = name
        self.formatVersion = formatVersion
        self.syncSafeMode = syncSafeMode
        self.hasSyncConflict = hasSyncConflict
        self.conflictFiles = conflictFiles
        self.catalogPath = catalogPath
        self.itemCount = itemCount
        self.folderCount = folderCount
        self.tagCount = tagCount
        self.cloudProvider = cloudProvider
        self.isCatalogDataless = isCatalogDataless
        self.storeSuspended = storeSuspended
        self.dataVersion = dataVersion
        self.lastWriterDevice = lastWriterDevice
        self.lastWriterHost = lastWriterHost
        self.lastWriterTsMs = lastWriterTsMs
        self.writable = writable
        self.isCloudSyncedPath = isCloudSyncedPath
        self.xmpMode = xmpMode
        self.sourceProvider = sourceProvider
    }

    var isApplePhotos: Bool {
        sourceProvider == ApplePhotosURI.sourceProviderKey
            || RecentLibraryEntry.isApplePhotosMountPath(path)
    }
}
