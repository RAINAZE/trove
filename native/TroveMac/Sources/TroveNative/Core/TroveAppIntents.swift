import Foundation

#if canImport(AppIntents)
import AppIntents
#endif

// MARK: - Dual-Track Pure-CLT / Xcode CI Capability Introspection

/// Reports whether the running app bundle contains extracted `Metadata.appintents` actions
/// (injected automatically by Xcode CI's `appintentsmetadataprocessor`, gracefully omitted in
/// pure-CLT local development builds).
enum TroveAppIntentsSupport {
    static var isFrameworkAvailable: Bool {
        #if canImport(AppIntents)
        if #available(macOS 15.0, *) {
            return true
        }
        return false
        #else
        return false
        #endif
    }

    static var hasExtractedMetadataInBundle: Bool {
        Bundle.main.url(forResource: "Metadata", withExtension: "appintents") != nil
    }
}

#if canImport(AppIntents)

// MARK: - App Enums (macOS 15+ Shortcuts, Zero Swift Macros for Pure-CLT Compatibility)

@available(macOS 15.0, *)
enum TroveIntentSearchMode: String, AppEnum, Sendable {
    case keyword
    case semantic

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Search Mode"

    static let caseDisplayRepresentations: [TroveIntentSearchMode: DisplayRepresentation] = [
        .keyword: "Keyword & DSL",
        .semantic: "Semantic AI",
    ]
}

@available(macOS 15.0, *)
enum TroveIntentCaptureMode: String, AppEnum, Sendable {
    case selection
    case window
    case screen
    case clipboard

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Capture Mode"

    static let caseDisplayRepresentations: [TroveIntentCaptureMode: DisplayRepresentation] = [
        .selection: "Screen Selection",
        .window: "Window",
        .screen: "Full Screen",
        .clipboard: "Clipboard",
    ]

    var systemMode: TroveSystemIngestActions.CaptureMode {
        switch self {
        case .selection: return .selection
        case .window: return .window
        case .screen: return .screen
        case .clipboard: return .clipboard
        }
    }
}

// MARK: - 1. Search Assets Intent (Strict Private Vault & NO_MCP Isolation)

@available(macOS 15.0, *)
struct TroveSearchAssetsIntent: AppIntent {
    static let title: LocalizedStringResource = "Search Trove Assets"
    static let description = IntentDescription(
        "Search non-private assets in the active Trove library and return their Canonical URIs."
    )
    static let openAppWhenRun: Bool = false

    @Parameter(title: "Query", description: "Keywords or Trove search DSL (e.g. tag:poster ext:png star>=4).")
    var query: String

    @Parameter(title: "Mode", default: .keyword)
    var mode: TroveIntentSearchMode

    @Parameter(title: "Limit", default: 20)
    var limit: Int

    @Parameter(title: "Open Search in Trove", default: false)
    var openInApp: Bool

    init() {
        self.query = ""
        self.mode = .keyword
        self.limit = 20
        self.openInApp = false
    }

    init(query: String, mode: TroveIntentSearchMode = .keyword, limit: Int = 20, openInApp: Bool = false) {
        self.query = query
        self.mode = mode
        self.limit = limit
        self.openInApp = openInApp
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<[String]> & ProvidesDialog {
        if PrivacyVaultController.shared.isPrivacyShieldActive {
            return .result(
                value: [],
                dialog: IntentDialog(stringLiteral: TroveL10n.t(
                    "intents.blocked.privacy_shield",
                    fallback: "隐私护盾已开启，自动化检索已暂停"
                ))
            )
        }

        let cleanQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let clampedLimit = max(1, min(limit, TroveAppleScriptRuntime.maxScriptSearchLimit))

        if openInApp {
            var comps = URLComponents()
            comps.scheme = "trove"
            comps.host = "search"
            var qItems: [URLQueryItem] = []
            if !cleanQuery.isEmpty {
                qItems.append(URLQueryItem(name: "q", value: cleanQuery))
            }
            qItems.append(URLQueryItem(name: "mode", value: mode == .semantic ? "semantic" : "text"))
            comps.queryItems = qItems
            if let url = comps.url {
                TroveURLSchemeRouter.handle(url)
            }
        }

        let hits = TroveAppleScriptRuntime.searchVisibleAssets(
            query: cleanQuery.isEmpty ? nil : cleanQuery,
            tag: nil,
            ext: nil,
            limit: clampedLimit
        )
        let uris = hits.map(\.canonicalURI)
        let summary = TroveL10n.f(
            "intents.search.result_dialog",
            fallback: "已找到 %lld 项公开素材",
            uris.count
        )
        return .result(value: uris, dialog: IntentDialog(stringLiteral: summary))
    }
}

// MARK: - 2. Open Asset by Canonical URI or ID Intent

@available(macOS 15.0, *)
struct TroveOpenAssetByLinkIntent: AppIntent {
    static let title: LocalizedStringResource = "Open Asset Link in Trove"
    static let description = IntentDescription(
        "Open a Trove Canonical URI (trove://a/<lib>/<id>?sha256=&t=&xywh=&page=) or asset ID in Trove."
    )
    static let openAppWhenRun: Bool = true

    @Parameter(title: "Link or Asset ID", description: "Canonical URI, trove://item/<id>, or raw asset ID.")
    var linkOrAssetId: String

    init() {
        self.linkOrAssetId = ""
    }

    init(linkOrAssetId: String) {
        self.linkOrAssetId = linkOrAssetId
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<Bool> & ProvidesDialog {
        if PrivacyVaultController.shared.isPrivacyShieldActive {
            return .result(
                value: false,
                dialog: IntentDialog(stringLiteral: TroveL10n.t(
                    "intents.blocked.privacy_shield",
                    fallback: "隐私护盾已开启，自动化检索已暂停"
                ))
            )
        }

        let trimmed = linkOrAssetId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .result(
                value: false,
                dialog: IntentDialog(stringLiteral: TroveL10n.t(
                    "intents.open.missing_link",
                    fallback: "请提供有效的 Trove 永久链接或素材 ID"
                ))
            )
        }

        let urlToRoute: URL?
        if trimmed.lowercased().hasPrefix("trove://") {
            urlToRoute = URL(string: trimmed)
        } else {
            let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? trimmed
            urlToRoute = URL(string: "trove://item/\(encoded)")
        }

        guard let targetURL = urlToRoute else {
            return .result(
                value: false,
                dialog: IntentDialog(stringLiteral: TroveL10n.t(
                    "intents.open.invalid_link",
                    fallback: "链接格式无效，无法在 Trove 中打开"
                ))
            )
        }

        let opened = await TroveURLSchemeRouter.routeWithOutcome(targetURL).succeeded
        let msg = opened
            ? TroveL10n.t("intents.open.done", fallback: "已在 Trove 中打开目标素材")
            : TroveL10n.t("intents.open.not_found", fallback: "未找到对应的公开素材")
        return .result(value: opened, dialog: IntentDialog(stringLiteral: msg))
    }
}

// MARK: - 3. Quick Collect Remote URL Intent

@available(macOS 15.0, *)
struct TroveQuickCollectURLIntent: AppIntent {
    static let title: LocalizedStringResource = "Collect URL to Trove"
    static let description = IntentDescription(
        "Collect a validated http:// or https:// media URL into the active writable Trove library."
    )
    static let openAppWhenRun: Bool = false

    @Parameter(title: "URL")
    var url: URL

    @Parameter(title: "Tags", description: "Optional comma-separated tag names.")
    var tags: String?

    @Parameter(title: "Folder ID", description: "Optional non-vault target folder identifier.")
    var folderId: String?

    init() {
        self.url = URL(string: "https://example.com")!
        self.tags = nil
        self.folderId = nil
    }

    init(url: URL, tags: String? = nil, folderId: String? = nil) {
        self.url = url
        self.tags = tags
        self.folderId = folderId
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<Bool> & ProvidesDialog {
        guard !PrivacyVaultController.shared.isPrivacyShieldActive else {
            return .result(
                value: false,
                dialog: IntentDialog(stringLiteral: TroveL10n.t(
                    "intents.blocked.privacy_shield",
                    fallback: "隐私护盾已开启，自动化采集已暂停"
                ))
            )
        }
        guard let validURL = TroveSystemIngestActions.validatedRemoteHTTPURL(from: url.absoluteString) else {
            return .result(
                value: false,
                dialog: IntentDialog(stringLiteral: TroveL10n.t(
                    "intents.collect.invalid_url",
                    fallback: "仅支持采集有效的 http:// 或 https:// 网址"
                ))
            )
        }

        let active = WorkspaceWindowManager.shared.activeAppState
        guard active.libHandle != nil else {
            return .result(
                value: false,
                dialog: IntentDialog(stringLiteral: TroveL10n.t(
                    "deeplink.error.no_library",
                    fallback: "请先打开一个资源库"
                ))
            )
        }
        guard active.isWritable else {
            return .result(
                value: false,
                dialog: IntentDialog(stringLiteral: active.readOnlyReasonMessage)
            )
        }

        let cleanFolder = folderId?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let cleanFolder, !cleanFolder.isEmpty,
           TroveAutomationPrivacyGuard.excludedFolderIds(for: active).contains(cleanFolder)
        {
            return .result(
                value: false,
                dialog: IntentDialog(stringLiteral: TroveL10n.t(
                    "intents.collect.vault_blocked",
                    fallback: "无法通过自动化向私密空间文件夹采集素材"
                ))
            )
        }

        let parsedTags = tags.map { TroveFormat.parseTags($0) }
        let ok = await TroveSystemIngestActions.collectRemoteURL(
            validURL.absoluteString,
            in: active,
            targetFolderId: (cleanFolder?.isEmpty == false) ? cleanFolder : nil,
            tags: parsedTags,
            showToast: true
        )
        let msg = ok
            ? TroveL10n.t("intents.collect.done", fallback: "已提交网址采集至 Trove")
            : TroveL10n.t("intents.collect.failed", fallback: "采集网址未完成，请检查网络或资源库状态")
        return .result(value: ok, dialog: IntentDialog(stringLiteral: msg))
    }
}

// MARK: - 4. Quick Clip Text / Prompt Intent

@available(macOS 15.0, *)
struct TroveQuickClipTextIntent: AppIntent {
    static let title: LocalizedStringResource = "Clip Text to Trove"
    static let description = IntentDescription(
        "Save a prompt, palette, code snippet, or note into the active writable Trove library."
    )
    static let openAppWhenRun: Bool = false

    @Parameter(title: "Text")
    var text: String

    @Parameter(title: "Title")
    var title: String?

    @Parameter(title: "Tags")
    var tags: String?

    @Parameter(title: "Source URL")
    var sourceURL: URL?

    init() {
        self.text = ""
        self.title = nil
        self.tags = nil
        self.sourceURL = nil
    }

    init(text: String, title: String? = nil, tags: String? = nil, sourceURL: URL? = nil) {
        self.text = text
        self.title = title
        self.tags = tags
        self.sourceURL = sourceURL
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<Bool> & ProvidesDialog {
        guard !PrivacyVaultController.shared.isPrivacyShieldActive else {
            return .result(
                value: false,
                dialog: IntentDialog(stringLiteral: TroveL10n.t(
                    "intents.blocked.privacy_shield",
                    fallback: "隐私护盾已开启，自动化剪藏已暂停"
                ))
            )
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= TroveSystemIngestActions.maxClippedTextBytes else {
            return .result(
                value: false,
                dialog: IntentDialog(stringLiteral: TroveL10n.t(
                    "intents.clip.invalid_text",
                    fallback: "剪藏文本不能为空且不可超过 256 KB"
                ))
            )
        }

        let active = WorkspaceWindowManager.shared.activeAppState
        guard active.libHandle != nil else {
            return .result(
                value: false,
                dialog: IntentDialog(stringLiteral: TroveL10n.t(
                    "deeplink.error.no_library",
                    fallback: "请先打开一个资源库"
                ))
            )
        }
        guard active.isWritable else {
            return .result(
                value: false,
                dialog: IntentDialog(stringLiteral: active.readOnlyReasonMessage)
            )
        }

        let safeSource = sourceURL.flatMap { TroveSystemIngestActions.validatedRemoteHTTPURL(from: $0.absoluteString)?.absoluteString }
        let parsedTags = tags.map { TroveFormat.parseTags($0) } ?? []
        let ok = await TroveSystemIngestActions.clipText(
            trimmed,
            in: active,
            titleOverride: title?.trimmingCharacters(in: .whitespacesAndNewlines),
            targetFolderId: nil,
            tags: parsedTags,
            sourceURL: safeSource,
            showToast: true
        )
        let msg = ok
            ? TroveL10n.t("intents.clip.done", fallback: "已保存文本剪藏至 Trove")
            : TroveL10n.t("intents.clip.failed", fallback: "保存文本剪藏失败")
        return .result(value: ok, dialog: IntentDialog(stringLiteral: msg))
    }
}

// MARK: - 5. Quick Screen / Clipboard Capture Intent

@available(macOS 15.0, *)
struct TroveQuickCaptureIntent: AppIntent {
    static let title: LocalizedStringResource = "Quick Capture to Trove"
    static let description = IntentDescription(
        "Capture a screen region, window, full screen, or clipboard payload into Trove."
    )
    static let openAppWhenRun: Bool = true

    @Parameter(title: "Capture Mode", default: .selection)
    var mode: TroveIntentCaptureMode

    init() {
        self.mode = .selection
    }

    init(mode: TroveIntentCaptureMode = .selection) {
        self.mode = mode
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<Bool> & ProvidesDialog {
        guard !PrivacyVaultController.shared.isPrivacyShieldActive else {
            return .result(
                value: false,
                dialog: IntentDialog(stringLiteral: TroveL10n.t(
                    "intents.blocked.privacy_shield",
                    fallback: "隐私护盾已开启，快捷采集已暂停"
                ))
            )
        }
        let active = WorkspaceWindowManager.shared.activeAppState
        let captured = await TroveSystemIngestActions.captureScreenshot(
            mode: mode.systemMode,
            in: active,
            targetFolderId: nil
        )
        let msg = captured
            ? TroveL10n.t("intents.capture.done", fallback: "已完成快捷采集")
            : TroveL10n.t("intents.capture.cancelled", fallback: "快捷采集已取消或未产生素材")
        return .result(value: captured, dialog: IntentDialog(stringLiteral: msg))
    }
}

// MARK: - App Shortcuts Provider (Exposed Automatically When Metadata.appintents Is Present)

@available(macOS 15.0, *)
struct TroveShortcutsProvider: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: TroveSearchAssetsIntent(),
            phrases: [
                "Search assets in \(.applicationName)",
                "Find visuals in \(.applicationName)",
            ],
            shortTitle: "Search Assets",
            systemImageName: "magnifyingglass"
        )
        AppShortcut(
            intent: TroveOpenAssetByLinkIntent(),
            phrases: [
                "Open link in \(.applicationName)",
                "Reveal asset in \(.applicationName)",
            ],
            shortTitle: "Open Asset Link",
            systemImageName: "link"
        )
        AppShortcut(
            intent: TroveQuickCollectURLIntent(),
            phrases: [
                "Collect URL to \(.applicationName)",
                "Save link to \(.applicationName)",
            ],
            shortTitle: "Collect URL",
            systemImageName: "square.and.arrow.down"
        )
        AppShortcut(
            intent: TroveQuickCaptureIntent(),
            phrases: [
                "Capture to \(.applicationName)",
                "Quick capture in \(.applicationName)",
            ],
            shortTitle: "Quick Capture",
            systemImageName: "camera.viewfinder"
        )
    }
}

#endif
