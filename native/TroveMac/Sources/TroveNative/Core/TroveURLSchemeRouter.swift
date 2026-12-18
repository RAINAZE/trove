import AppKit
import Foundation
import SQLite3

extension Notification.Name {
    static let troveCanonicalAnchorHighlight = Notification.Name("trove.canonicalAnchorHighlight")
    static let troveCanonicalRevisionRequested = Notification.Name("trove.canonicalRevisionRequested")
}

/// Strict callback URL scheme allowlist for `trove://x-callback-url/...` to prevent open-redirect
/// and dangerous scheme abuse (`javascript:`, `file:`, arbitrary web phishing URLs).
enum TroveXCallbackPolicy {
    static let allowedCallbackSchemes: Set<String> = [
        "shortcuts",
        "obsidian",
        "raycast",
        "alfred",
        "bear",
        "craftdocs",
        "things",
        "drafts",
        "x-devonthink-item",
        "kmtrigger",
        "hammerspoon",
        "vscode",
        "cursor",
        "figma",
        "blender",
        "trove",
    ]

    static func validatedCallbackURL(from raw: String?) -> URL? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.count <= 2048,
              !trimmed.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }),
              let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              allowedCallbackSchemes.contains(scheme)
        else { return nil }
        return url
    }

    static func appendingQueryParameters(_ params: [String: String], to baseURL: URL) -> URL? {
        guard var comps = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            return nil
        }
        var merged = comps.queryItems ?? []
        for (k, v) in params.sorted(by: { $0.key < $1.key }) {
            merged.removeAll { $0.name == k }
            merged.append(URLQueryItem(name: k, value: v))
        }
        comps.queryItems = merged
        return comps.url
    }

    @MainActor
    static func dispatch(baseURL: URL?, params: [String: String]) {
        guard let baseURL,
              let finalURL = appendingQueryParameters(params, to: baseURL)
        else { return }
        NSWorkspace.shared.open(finalURL)
    }
}

/// Routes incoming `trove://` URLs:
/// - `trove://a/<library_id>/<asset_id>[?sha256=&rev=&t=&xywh=&page=]`: Canonical Asset URI with 3-layer CAS self-healing & anchor jump
/// - `trove://item/<id>[?lib=&sha256=&rev=&t=&xywh=&page=]`: legacy item deep link (also supports CAS self-healing & anchors)
/// - `trove://x-callback-url/<action>?...&x-success=&x-error=`: controlled x-callback-url with strict scheme allowlist
/// - `trove://search?q=<query>[&scope=<scope>][&mode=semantic|text]`: runs search in active library
/// - `trove://collect?url=<http(s)Url>[&tags=a,b][&folder=<folderId>]`: collects remote URL into active library
/// - `trove://clip?text=<text>[&title=<title>][&tags=a,b][&folder=<folderId>][&url=<sourceUrl>]`: saves text/Prompt clip
/// - `trove://capture[?mode=selection|window|screen|clipboard][&folder=<folderId>]`: captures screenshot or clipboard
/// - `trove://scope/<all|inbox|unfiled|untagged|missing|cloudonly|trash|pick|reject|stacks|people|moodboards>`
///   (plus `trove://scope/folder/<id>`, `trove://scope/tag/<name>`, `trove://scope/smart/<id>`, `trove://scope/person/<id>`)
/// - `trove://open?path=<encodedPath>`: validates & opens a `.trovelib`, Eagle `.library`, or registered In-Place directory
/// - `trove://settings[/<general|browsing|intelligence|ingest|mcp|sync>]`: opens Settings window
@MainActor
enum TroveURLSchemeRouter {
    struct RouteOutcome: Sendable {
        let succeeded: Bool
        let errorCode: String?
        let errorMessage: String?
        let payload: [String: String]

        static func ok(_ payload: [String: String] = [:]) -> RouteOutcome {
            RouteOutcome(succeeded: true, errorCode: nil, errorMessage: nil, payload: payload)
        }

        static func failure(code: String, message: String) -> RouteOutcome {
            RouteOutcome(succeeded: false, errorCode: code, errorMessage: message, payload: [:])
        }
    }

    static func isTroveURL(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "trove"
    }

    static func handle(_ url: URL) {
        guard isTroveURL(url) else { return }
        TroveDiagnostics.shared.log("Handling deep link: \(url.scheme ?? "")://\(url.host ?? "")", level: .info, category: .app)

        Task { @MainActor in
            _ = await routeWithOutcome(url)
        }
    }

    @discardableResult
    static func routeWithOutcome(_ url: URL) async -> RouteOutcome {
        let host = (url.host ?? "").lowercased()
        let parts = url.pathComponents.filter { $0 != "/" && !$0.isEmpty }
        let queryItems = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []

        func queryValue(_ name: String) -> String? {
            queryItems.first(where: { $0.name.lowercased() == name.lowercased() })?.value?
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        // Boss-Key Privacy Shield blocks every content-revealing or library-mutating automation route.
        if PrivacyVaultController.shared.isPrivacyShieldActive {
            focusMainWindow()
            if host == "x-callback-url" {
                let errURL = TroveXCallbackPolicy.validatedCallbackURL(from: queryValue("x-error"))
                TroveXCallbackPolicy.dispatch(baseURL: errURL, params: [
                    "errorCode": "privacy_shield_active",
                    "errorMessage": "Privacy Shield is active",
                ])
            }
            return .failure(code: "privacy_shield_active", message: "Privacy Shield is active")
        }

        switch host {
        case "x-callback-url":
            return await handleXCallbackURL(parts: parts, queryItems: queryItems)

        case "a":
            guard let canonical = TroveCanonicalURI.parse(url) else {
                WorkspaceWindowManager.shared.activeAppState.showToast(
                    TroveL10n.t("deeplink.error.invalid_canonical", fallback: "永久链接格式无效，缺少资源库或素材标识"),
                    severity: .warning
                )
                return .failure(code: "invalid_canonical_uri", message: "Invalid canonical URI")
            }
            return await handleOpenCanonical(canonical, openLightbox: true)

        case "open":
            guard let rawPath = queryValue("path"), !rawPath.isEmpty else {
                WorkspaceWindowManager.shared.activeAppState.showToast(
                    TroveL10n.t("deeplink.error.missing_path", fallback: "链接缺少资源库路径参数"),
                    severity: .warning
                )
                return .failure(code: "missing_path", message: "Missing library path")
            }
            let opened = handleOpenLibrary(rawPath: rawPath)
            return opened
                ? .ok(["path": rawPath])
                : .failure(code: "invalid_library", message: "Invalid library path")

        case "item":
            guard let canonical = TroveCanonicalURI.parse(url) else {
                WorkspaceWindowManager.shared.activeAppState.showToast(
                    TroveL10n.t("deeplink.error.missing_item", fallback: "链接缺少素材 ID"),
                    severity: .warning
                )
                return .failure(code: "missing_item", message: "Missing asset ID")
            }
            return await handleOpenCanonical(canonical, openLightbox: true)

        case "search":
            let rawQuery = queryValue("q") ?? queryValue("query") ?? parts.first ?? ""
            let scopeName = queryValue("scope")
            let mode = queryValue("mode")
            let ok = await handleSearch(query: rawQuery, scopeName: scopeName, mode: mode)
            return ok
                ? .ok(["query": rawQuery])
                : .failure(code: "search_failed", message: "Search unavailable")

        case "collect":
            guard let rawURL = queryValue("url"), !rawURL.isEmpty else {
                focusMainWindow()
                WorkspaceWindowManager.shared.activeAppState.showToast(
                    TroveL10n.t("deeplink.error.missing_collect_url", fallback: "采集链接缺少 url 参数"),
                    severity: .warning
                )
                return .failure(code: "missing_collect_url", message: "Missing URL parameter")
            }
            let tagsRaw = queryValue("tags")
            let parsedTags = tagsRaw.map { TroveFormat.parseTags($0) }
            let folderId = queryValue("folder") ?? queryValue("folderId")
            let ok = await handleCollectURL(rawURL: rawURL, tags: parsedTags, folderId: folderId)
            return ok
                ? .ok(["url": rawURL])
                : .failure(code: "collect_failed", message: "Collection failed")

        case "clip":
            guard let rawText = queryValue("text") ?? queryValue("content") ?? queryValue("prompt"),
                  !rawText.isEmpty
            else {
                focusMainWindow()
                WorkspaceWindowManager.shared.activeAppState.showToast(
                    TroveL10n.t("deeplink.error.missing_clip_text", fallback: "剪藏链接缺少 text 参数"),
                    severity: .warning
                )
                return .failure(code: "missing_clip_text", message: "Missing clip text")
            }
            let title = queryValue("title") ?? queryValue("name")
            let tagsRaw = queryValue("tags")
            let parsedTags = tagsRaw.map { TroveFormat.parseTags($0) } ?? []
            let folderId = queryValue("folder") ?? queryValue("folderId")
            let sourceURL = queryValue("url") ?? queryValue("source")
            let ok = await handleClipText(
                rawText: rawText,
                title: title,
                tags: parsedTags,
                folderId: folderId,
                sourceURL: sourceURL
            )
            return ok
                ? .ok(["status": "clipped"])
                : .failure(code: "clip_failed", message: "Clip failed")

        case "capture":
            let mode = TroveSystemIngestActions.CaptureMode(rawQueryValue: queryValue("mode") ?? parts.first)
            let folderId = queryValue("folder") ?? queryValue("folderId")
            let ok = await handleCapture(mode: mode, folderId: folderId)
            return ok
                ? .ok(["mode": mode.rawValue])
                : .failure(code: "capture_cancelled", message: "Capture cancelled")

        case "scope":
            let scopeName = (parts.first ?? queryValue("name") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let scopeArg = parts.count > 1 ? parts[1] : (queryValue("id") ?? queryValue("value"))
            guard !scopeName.isEmpty else {
                WorkspaceWindowManager.shared.activeAppState.showToast(
                    TroveL10n.t("deeplink.error.missing_scope", fallback: "链接缺少视图范围参数"),
                    severity: .warning
                )
                return .failure(code: "missing_scope", message: "Missing scope parameter")
            }
            let ok = await handleSwitchScope(name: scopeName, argument: scopeArg)
            return ok
                ? .ok(["scope": scopeName])
                : .failure(code: "scope_failed", message: "Unable to switch scope")

        case "settings":
            let tabName = (parts.first ?? queryValue("tab") ?? "").lowercased()
            let tab = parseSettingsTab(tabName) ?? .general
            WorkspaceWindowManager.shared.activeAppState.openSettings(tab: tab)
            return .ok(["tab": tabName.isEmpty ? "general" : tabName])

        default:
            WorkspaceWindowManager.shared.activeAppState.showToast(
                TroveL10n.f("deeplink.error.unsupported_route", fallback: "不支持的 Trove 链接路径：%@", host.isEmpty ? url.absoluteString : host),
                severity: .warning
            )
            return .failure(code: "unsupported_route", message: "Unsupported route")
        }
    }

    // MARK: - Controlled `x-callback-url` Dispatcher

    private static func handleXCallbackURL(parts: [String], queryItems: [URLQueryItem]) async -> RouteOutcome {
        func q(_ name: String) -> String? {
            queryItems.first(where: { $0.name.lowercased() == name.lowercased() })?.value?
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let action = (parts.first ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let rawSuccess = q("x-success")
        let rawError = q("x-error")
        let rawCancel = q("x-cancel")
        let successURL = TroveXCallbackPolicy.validatedCallbackURL(from: rawSuccess)
        let errorURL = TroveXCallbackPolicy.validatedCallbackURL(from: rawError)
        let cancelURL = TroveXCallbackPolicy.validatedCallbackURL(from: rawCancel)

        if let rawSuccess, !rawSuccess.isEmpty, successURL == nil {
            TroveDiagnostics.shared.log("Rejected x-callback-url x-success with disallowed scheme", level: .warning, category: .app)
        }
        if let rawError, !rawError.isEmpty, errorURL == nil {
            TroveDiagnostics.shared.log("Rejected x-callback-url x-error with disallowed scheme", level: .warning, category: .app)
        }

        let outcome: RouteOutcome
        switch action {
        case "a", "open-asset", "item", "resolve":
            let openUI = (action != "resolve")
            let rawTargetURI = q("uri") ?? q("url")
            let canonical: TroveCanonicalURI?
            if let rawTargetURI, let parsedURL = URL(string: rawTargetURI), let parsed = TroveCanonicalURI.parse(parsedURL) {
                canonical = parsed
            } else {
                let libId = parts.count >= 3 ? parts[1] : (q("lib") ?? q("library"))
                let assetId = parts.count >= 3 ? parts[2] : (parts.count == 2 ? parts[1] : (q("id") ?? q("asset") ?? ""))
                if !assetId.isEmpty {
                    canonical = TroveCanonicalURI(
                        libraryId: (libId?.isEmpty == false) ? libId : nil,
                        assetId: assetId,
                        sha256Prefix: TroveCanonicalURI.sanitizedHexPrefix(q("sha256")),
                        revision: q("rev").flatMap(Int.init).flatMap { $0 >= 1 ? $0 : nil },
                        timeRange: q("t").flatMap(TroveTimeRangeAnchor.parse),
                        region: q("xywh").flatMap(TroveSpatialRegionAnchor.parse),
                        page: q("page").flatMap(Int.init).flatMap { $0 >= 1 ? $0 : nil }
                    )
                } else {
                    canonical = nil
                }
            }
            if let canonical {
                outcome = await handleOpenCanonical(canonical, openLightbox: openUI, silentResolveOnly: !openUI)
            } else {
                outcome = .failure(code: "missing_item", message: "Missing asset ID or canonical URI")
            }

        case "search":
            let ok = await handleSearch(query: q("q") ?? q("query") ?? "", scopeName: q("scope"), mode: q("mode"))
            outcome = ok ? .ok(["query": q("q") ?? q("query") ?? ""]) : .failure(code: "search_failed", message: "Search failed")

        case "collect":
            if let rawURL = q("url"), !rawURL.isEmpty {
                let tags = q("tags").map { TroveFormat.parseTags($0) }
                let ok = await handleCollectURL(rawURL: rawURL, tags: tags, folderId: q("folder") ?? q("folderId"))
                outcome = ok ? .ok(["url": rawURL]) : .failure(code: "collect_failed", message: "Collection failed")
            } else {
                outcome = .failure(code: "missing_collect_url", message: "Missing url parameter")
            }

        case "clip":
            if let rawText = q("text") ?? q("content") ?? q("prompt"), !rawText.isEmpty {
                let tags = q("tags").map { TroveFormat.parseTags($0) } ?? []
                let ok = await handleClipText(
                    rawText: rawText,
                    title: q("title") ?? q("name"),
                    tags: tags,
                    folderId: q("folder") ?? q("folderId"),
                    sourceURL: q("url") ?? q("source")
                )
                outcome = ok ? .ok(["status": "clipped"]) : .failure(code: "clip_failed", message: "Clip failed")
            } else {
                outcome = .failure(code: "missing_clip_text", message: "Missing text parameter")
            }

        case "capture":
            let mode = TroveSystemIngestActions.CaptureMode(rawQueryValue: q("mode"))
            let ok = await handleCapture(mode: mode, folderId: q("folder") ?? q("folderId"))
            if ok {
                outcome = .ok(["mode": mode.rawValue])
            } else {
                TroveXCallbackPolicy.dispatch(baseURL: cancelURL ?? errorURL, params: ["status": "cancelled"])
                return .failure(code: "capture_cancelled", message: "Capture cancelled")
            }

        case "scope":
            let scopeName = q("name") ?? (parts.count > 1 ? parts[1] : "")
            let scopeArg = q("id") ?? q("value") ?? (parts.count > 2 ? parts[2] : nil)
            if !scopeName.isEmpty {
                let ok = await handleSwitchScope(name: scopeName, argument: scopeArg)
                outcome = ok ? .ok(["scope": scopeName]) : .failure(code: "scope_failed", message: "Unable to switch scope")
            } else {
                outcome = .failure(code: "missing_scope", message: "Missing scope parameter")
            }

        default:
            outcome = .failure(code: "unsupported_action", message: "Unsupported x-callback-url action")
        }

        if outcome.succeeded {
            TroveXCallbackPolicy.dispatch(baseURL: successURL, params: outcome.payload)
        } else {
            TroveXCallbackPolicy.dispatch(baseURL: errorURL, params: [
                "errorCode": outcome.errorCode ?? "unknown_error",
                "errorMessage": outcome.errorMessage ?? "Operation failed",
            ])
        }
        return outcome
    }

    // MARK: - Three-Layer CAS Self-Healing Canonical URI Resolution

    private static func handleOpenCanonical(
        _ canonical: TroveCanonicalURI,
        openLightbox: Bool,
        silentResolveOnly: Bool = false
    ) async -> RouteOutcome {
        let mgr = WorkspaceWindowManager.shared
        let active = mgr.activeAppState
        await waitForActiveLibraryIfLoading(active)

        // Layer 1: Direct O(1) lookup across matching library session (or any open session when libraryId omitted)
        if let hit = locateOpenSession(for: canonical, manager: mgr) {
            return presentResolvedAsset(
                session: hit.session,
                itemIdx: hit.itemIdx,
                resolvedItemId: hit.itemId,
                canonical: canonical,
                healedViaCAS: false,
                openLightbox: openLightbox,
                silentResolveOnly: silentResolveOnly
            )
        }

        // Layer 2: Auto-locate & open target library via STATE_DIR registries when `library_id` is not open
        if let wantedLibId = canonical.libraryId,
           !wantedLibId.isEmpty,
           !isLibraryIdCurrentlyOpen(wantedLibId, manager: mgr),
           let diskPath = resolveLibraryPathFromRegistries(libraryId: wantedLibId, recentLibraries: active.recentLibraries)
        {
            if !silentResolveOnly, handleOpenLibrary(rawPath: diskPath) {
                let targetSession = mgr.sessions.values.first(where: { sessionMatchesPath($0, diskPath) }) ?? mgr.activeAppState
                await waitForActiveLibraryIfLoading(targetSession)
                if let hit = locateOpenSession(for: canonical, manager: mgr) {
                    return presentResolvedAsset(
                        session: hit.session,
                        itemIdx: hit.itemIdx,
                        resolvedItemId: hit.itemId,
                        canonical: canonical,
                        healedViaCAS: false,
                        openLightbox: openLightbox,
                        silentResolveOnly: silentResolveOnly
                    )
                }
            }
        }

        // Layer 3: CAS SHA-256 self-healing lookup (`idx_assets_sha256`) when asset_id changed across migration/reimport
        if let shaPrefix = canonical.sha256Prefix {
            let candidateSessions = orderedCandidateSessions(preferredLibraryId: canonical.libraryId, manager: mgr)
            for session in candidateSessions {
                if let healedId = await lookupItemIdBySHA256Prefix(shaPrefix, in: session),
                   let idx = session.itemIndex(forItemId: healedId)
                {
                    return presentResolvedAsset(
                        session: session,
                        itemIdx: idx,
                        resolvedItemId: healedId,
                        canonical: canonical,
                        healedViaCAS: true,
                        openLightbox: openLightbox,
                        silentResolveOnly: silentResolveOnly
                    )
                }
            }
        }

        if !silentResolveOnly {
            focusMainWindow(for: active)
            if active.libHandle == nil {
                active.showToast(
                    TroveL10n.t("deeplink.error.no_library", fallback: "请先打开一个资源库"),
                    severity: .warning
                )
            } else {
                active.showToast(
                    TroveL10n.f("deeplink.error.item_not_found", fallback: "未在当前资源库中找到素材 %@", canonical.assetId),
                    severity: .warning
                )
            }
        }
        return .failure(code: "not_found", message: "Asset not found")
    }

    private static func presentResolvedAsset(
        session: AppState,
        itemIdx: UInt32,
        resolvedItemId: String,
        canonical: TroveCanonicalURI,
        healedViaCAS: Bool,
        openLightbox: Bool,
        silentResolveOnly: Bool
    ) -> RouteOutcome {
        // Strict zero-existence-oracle guard for Private Vault / NO_MCP
        if silentResolveOnly {
            guard TroveAutomationPrivacyGuard.isAssetExposedToAutomation(itemIdx: itemIdx, in: session),
                  let uri = TroveAutomationPrivacyGuard.canonicalURIString(forItemIdx: itemIdx, in: session)
            else {
                return .failure(code: "not_found", message: "Asset not found")
            }
            return .ok([
                "assetId": resolvedItemId,
                "libraryId": TroveAutomationPrivacyGuard.resolvedLibraryId(for: session),
                "canonicalUri": uri,
                "healed": healedViaCAS ? "1" : "0",
            ])
        }

        focusMainWindow(for: session)
        if session.isItemHiddenInLockedVault(itemIdx: itemIdx) {
            session.showLockedVaultBlockedToast()
            return .failure(code: "not_found", message: "Asset not found")
        }

        session.compareItemIndices = nil
        session.surveyItemIndices = nil
        session.revealAndSelectItem(itemId: resolvedItemId)
        if openLightbox {
            session.openLightbox(itemIdx: itemIdx)
        }

        dispatchCanonicalAnchors(itemId: resolvedItemId, canonical: canonical, in: session)

        if healedViaCAS {
            session.showToast(
                TroveL10n.t("deeplink.canonical.healed_cas", fallback: "已通过 SHA-256 指纹自动自愈定位目标素材"),
                severity: .info
            )
        }

        let resolvedURI = TroveAutomationPrivacyGuard.canonicalURIString(forItemIdx: itemIdx, in: session)
            ?? TroveCanonicalURI.buildString(
                libraryId: TroveAutomationPrivacyGuard.resolvedLibraryId(for: session),
                assetId: resolvedItemId,
                sha256Hex: canonical.sha256Prefix
            )
        return .ok([
            "assetId": resolvedItemId,
            "libraryId": TroveAutomationPrivacyGuard.resolvedLibraryId(for: session),
            "canonicalUri": resolvedURI,
            "healed": healedViaCAS ? "1" : "0",
        ])
    }

    private static func dispatchCanonicalAnchors(
        itemId: String,
        canonical: TroveCanonicalURI,
        in session: AppState
    ) {
        if let timeRange = canonical.timeRange {
            var info: [String: Any] = [
                "itemId": itemId,
                "seconds": timeRange.startSeconds,
            ]
            if let end = timeRange.endSeconds {
                info["endSeconds"] = end
            }
            NotificationCenter.default.post(name: .troveLightboxSeekVideo, object: nil, userInfo: info)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
                NotificationCenter.default.post(name: .troveLightboxSeekVideo, object: nil, userInfo: info)
            }
        }

        if let page = canonical.page, page >= 1 {
            let info: [String: Any] = ["itemId": itemId, "page": page]
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.10) {
                NotificationCenter.default.post(name: .troveJumpToBookPage, object: nil, userInfo: info)
            }
        }

        if let region = canonical.region {
            let info: [String: Any] = [
                "itemId": itemId,
                "x": region.x,
                "y": region.y,
                "w": region.w,
                "h": region.h,
                "isPercent": region.isPercent,
            ]
            NotificationCenter.default.post(name: .troveCanonicalAnchorHighlight, object: nil, userInfo: info)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) {
                NotificationCenter.default.post(name: .troveCanonicalAnchorHighlight, object: nil, userInfo: info)
            }
        }

        if let rev = canonical.revision, rev >= 1 {
            let info: [String: Any] = [
                "itemId": itemId,
                "revision": rev,
            ]
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) {
                NotificationCenter.default.post(name: .troveCanonicalRevisionRequested, object: nil, userInfo: info)
            }
        }
    }

    private static func orderedCandidateSessions(
        preferredLibraryId: String?,
        manager: WorkspaceWindowManager
    ) -> [AppState] {
        var all: [AppState] = []
        let active = manager.activeAppState
        if active.libHandle != nil {
            all.append(active)
        }
        for s in manager.sessions.values where s !== active && s.libHandle != nil {
            all.append(s)
        }
        guard let wanted = preferredLibraryId, !wanted.isEmpty else { return all }
        return all.sorted { lhs, rhs in
            let lMatch = TroveAutomationPrivacyGuard.resolvedLibraryId(for: lhs) == wanted
            let rMatch = TroveAutomationPrivacyGuard.resolvedLibraryId(for: rhs) == wanted
            return lMatch && !rMatch
        }
    }

    private static func isLibraryIdCurrentlyOpen(_ libraryId: String, manager: WorkspaceWindowManager) -> Bool {
        for s in manager.sessions.values where s.libHandle != nil {
            if TroveAutomationPrivacyGuard.resolvedLibraryId(for: s) == libraryId {
                return true
            }
        }
        return false
    }

    private static func locateOpenSession(
        for canonical: TroveCanonicalURI,
        manager: WorkspaceWindowManager
    ) -> (session: AppState, itemIdx: UInt32, itemId: String)? {
        let candidates = orderedCandidateSessions(preferredLibraryId: canonical.libraryId, manager: manager)
        for session in candidates {
            if let wantedLib = canonical.libraryId, !wantedLib.isEmpty {
                let sid = TroveAutomationPrivacyGuard.resolvedLibraryId(for: session)
                if sid != wantedLib { continue }
            }
            if let idx = session.itemIndex(forItemId: canonical.assetId) {
                return (session, idx, canonical.assetId)
            }
        }
        // Fallback across any other open library if the target asset was migrated without updating library_id.
        if canonical.libraryId != nil {
            for session in candidates {
                if let idx = session.itemIndex(forItemId: canonical.assetId) {
                    return (session, idx, canonical.assetId)
                }
            }
        }
        return nil
    }

    private static func sessionMatchesPath(_ session: AppState, _ targetPath: String) -> Bool {
        guard !session.libraryPath.isEmpty else { return false }
        let a = ImportPipelineController.canonicalNormalizedPath(URL(fileURLWithPath: session.libraryPath))
        let b = ImportPipelineController.canonicalNormalizedPath(URL(fileURLWithPath: targetPath))
        return a == b
    }

    /// Resolves a disk library path for a given immutable `library_id` using out-of-library `STATE_DIR`
    /// registries (`recent-libraries.json`, `inplace_registry.json`, and `manifest.json`).
    private static func resolveLibraryPathFromRegistries(
        libraryId: String,
        recentLibraries: [RecentLibraryEntry]
    ) -> String? {
        let fm = FileManager.default

        for entry in recentLibraries {
            if entry.libraryId == libraryId, fm.fileExists(atPath: entry.path) {
                return entry.path
            }
        }

        let stateRoot = TrovePaths.stateRoot()
        let appSupport = TrovePaths.appSupportDir()

        // 1. Check `STATE_DIR/inplace_registry.json`
        let inplaceReg = stateRoot.appendingPathComponent("inplace_registry.json")
        if let data = try? Data(contentsOf: inplaceReg),
           let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           let entries = root["roots"] as? [[String: Any]]
        {
            for entry in entries {
                let lid = FFIJSON.nonEmptyStr(entry, "library_id", "libraryId")
                if lid == libraryId,
                   let absPath = FFIJSON.nonEmptyStr(entry, "abs_path", "path"),
                   fm.fileExists(atPath: absPath)
                {
                    return absPath
                }
            }
        }

        // 2. Check persisted `recent-libraries.json`
        let recentFile = appSupport.appendingPathComponent("recent-libraries.json")
        if let data = try? Data(contentsOf: recentFile),
           let decoded = try? JSONDecoder().decode([RecentLibraryEntry].self, from: data)
        {
            for entry in decoded {
                if entry.libraryId == libraryId, fm.fileExists(atPath: entry.path) {
                    return entry.path
                }
                let manifestURL = URL(fileURLWithPath: entry.path).appendingPathComponent("manifest.json")
                if let mData = try? Data(contentsOf: manifestURL),
                   let mObj = (try? JSONSerialization.jsonObject(with: mData)) as? [String: Any],
                   FFIJSON.nonEmptyStr(mObj, "library_id", "libraryId") == libraryId,
                   fm.fileExists(atPath: entry.path)
                {
                    return entry.path
                }
            }
        }

        return nil
    }

    /// Decodes a lowercase hex SHA-256 prefix into tight `[lower, upper)` BLOB bounds for
    /// O(log N) B-tree range lookup on `assets.content_sha256` (32-byte `BLOB`).
    private static func sha256BlobBounds(fromLowerHex prefix: String) -> (lower: [UInt8], upper: [UInt8]?)? {
        let scalars = Array(prefix.utf8)
        guard !scalars.isEmpty, scalars.count <= 64 else { return nil }
        func nibble(_ byte: UInt8) -> UInt8? {
            switch byte {
            case 48...57: return byte - 48        // '0'...'9'
            case 97...102: return byte - 87       // 'a'...'f'
            default: return nil
            }
        }
        var lower: [UInt8] = []
        lower.reserveCapacity((scalars.count + 1) / 2)
        var i = 0
        while i + 1 < scalars.count {
            guard let hi = nibble(scalars[i]), let lo = nibble(scalars[i + 1]) else { return nil }
            lower.append((hi << 4) | lo)
            i += 2
        }
        let isOdd = (scalars.count % 2) == 1
        var upper: [UInt8]?
        if isOdd {
            guard let lastNib = nibble(scalars[scalars.count - 1]) else { return nil }
            lower.append(lastNib << 4)
            if lastNib < 15 {
                var u = lower
                u[u.count - 1] = (lastNib + 1) << 4
                upper = u
            } else {
                upper = incrementPrefixBytes(Array(lower.dropLast()))
            }
        } else {
            upper = incrementPrefixBytes(lower)
        }
        return (lower, upper)
    }

    private static func incrementPrefixBytes(_ bytes: [UInt8]) -> [UInt8]? {
        var idx = bytes.count - 1
        while idx >= 0 {
            if bytes[idx] < 0xFF {
                var out = Array(bytes[0...idx])
                out[idx] &+= 1
                return out
            }
            idx -= 1
        }
        return nil
    }

    /// O(log N) read-only indexed lookup on `idx_assets_sha256` for CAS self-healing.
    private static func lookupItemIdBySHA256Prefix(_ lowerPrefix: String, in session: AppState) async -> String? {
        let libPath = session.libraryPath
        guard !libPath.isEmpty else { return nil }
        let libraryId = TroveAutomationPrivacyGuard.resolvedLibraryId(for: session)
        let stateRoot = TrovePaths.stateRoot()
        let blobBounds = sha256BlobBounds(fromLowerHex: lowerPrefix)

        return await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            let managedDB = URL(fileURLWithPath: libPath).appendingPathComponent("catalog.sqlite").path
            let inplaceDB = stateRoot
                .appendingPathComponent("inplace", isDirectory: true)
                .appendingPathComponent(libraryId, isDirectory: true)
                .appendingPathComponent("catalog.sqlite")
                .path
            let dbPath: String? = fm.fileExists(atPath: managedDB)
                ? managedDB
                : (fm.fileExists(atPath: inplaceDB) ? inplaceDB : nil)
            guard let dbPath else { return nil }

            var db: OpaquePointer?
            guard sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK,
                  let db
            else {
                if let db { sqlite3_close(db) }
                return nil
            }
            defer { sqlite3_close(db) }

            sqlite3_exec(db, "PRAGMA query_only = ON; PRAGMA busy_timeout = 2000;", nil, nil, nil)
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

            // 1. Primary path: `assets.content_sha256` is stored as a 32-byte BLOB (indexed by `idx_assets_sha256`).
            if let bounds = blobBounds {
                let sql: String = bounds.upper != nil
                    ? "SELECT id FROM assets WHERE content_sha256 >= ?1 AND content_sha256 < ?2 AND is_deleted = 0 LIMIT 1;"
                    : "SELECT id FROM assets WHERE content_sha256 >= ?1 AND is_deleted = 0 LIMIT 1;"
                var stmt: OpaquePointer?
                if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt {
                    defer { sqlite3_finalize(stmt) }
                    _ = bounds.lower.withUnsafeBytes { raw in
                        sqlite3_bind_blob(stmt, 1, raw.baseAddress, Int32(raw.count), transient)
                    }
                    if let upper = bounds.upper {
                        _ = upper.withUnsafeBytes { raw in
                            sqlite3_bind_blob(stmt, 2, raw.baseAddress, Int32(raw.count), transient)
                        }
                    }
                    if sqlite3_step(stmt) == SQLITE_ROW, let cId = sqlite3_column_text(stmt, 0) {
                        return String(cString: cId)
                    }
                }
            }

            // 2. Fallback path for any legacy TEXT-encoded hex rows.
            let textSQL = "SELECT id FROM assets WHERE content_sha256 >= ?1 AND content_sha256 < ?2 AND is_deleted = 0 LIMIT 1;"
            var textStmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, textSQL, -1, &textStmt, nil) == SQLITE_OK, let textStmt else {
                return nil
            }
            defer { sqlite3_finalize(textStmt) }

            let upperBound = "\(lowerPrefix)g" // hex chars are '0'-'9','a'-'f', so 'g' is a tight upper bound
            lowerPrefix.withCString { cStr in
                _ = sqlite3_bind_text(textStmt, 1, cStr, -1, transient)
            }
            upperBound.withCString { cStr in
                _ = sqlite3_bind_text(textStmt, 2, cStr, -1, transient)
            }

            guard sqlite3_step(textStmt) == SQLITE_ROW, let cId = sqlite3_column_text(textStmt, 0) else {
                return nil
            }
            return String(cString: cId)
        }.value
    }

    @discardableResult
    private static func handleSearch(query: String, scopeName: String?, mode: String?) async -> Bool {
        let active = WorkspaceWindowManager.shared.activeAppState
        await waitForActiveLibraryIfLoading(active)
        guard !PrivacyVaultController.shared.isPrivacyShieldActive else {
            focusMainWindow(for: active)
            return false
        }
        focusMainWindow(for: active)

        guard active.libHandle != nil else {
            active.showToast(
                TroveL10n.t("deeplink.error.no_library", fallback: "请先打开一个资源库"),
                severity: .warning
            )
            return false
        }

        if active.lightboxItemIdx != nil {
            active.closeLightbox()
        }
        active.compareItemIndices = nil
        active.surveyItemIndices = nil

        if let scopeName, !scopeName.isEmpty, let targetScope = parseScope(name: scopeName) {
            if case .folder(let fid) = targetScope, active.isFolderHiddenInLockedVault(fid) {
                active.showLockedVaultBlockedToast()
                return false
            }
            active.setScope(targetScope)
        } else if active.scope.isNonWallScope {
            active.setScope(.all)
        }

        if let modeLower = mode?.lowercased() {
            if modeLower == "semantic" && active.searchMode != .semantic {
                active.toggleSearchMode()
            } else if (modeLower == "text" || modeLower == "keyword") && active.searchMode == .semantic {
                active.toggleSearchMode()
            }
        }

        active.searchText = query
        active.runQueryAndLayout()
        NotificationCenter.default.post(name: .troveFocusSearchField, object: NSApp.keyWindow)
        return true
    }

    @discardableResult
    private static func handleCollectURL(rawURL: String, tags: [String]?, folderId: String?) async -> Bool {
        let active = WorkspaceWindowManager.shared.activeAppState
        await waitForActiveLibraryIfLoading(active)
        guard !PrivacyVaultController.shared.isPrivacyShieldActive else {
            focusMainWindow(for: active)
            return false
        }
        focusMainWindow(for: active)
        return await TroveSystemIngestActions.collectRemoteURL(
            rawURL,
            in: active,
            targetFolderId: folderId,
            tags: tags,
            showToast: true
        )
    }

    @discardableResult
    private static func handleClipText(
        rawText: String,
        title: String?,
        tags: [String],
        folderId: String?,
        sourceURL: String?
    ) async -> Bool {
        let active = WorkspaceWindowManager.shared.activeAppState
        await waitForActiveLibraryIfLoading(active)
        guard !PrivacyVaultController.shared.isPrivacyShieldActive else {
            focusMainWindow(for: active)
            return false
        }
        focusMainWindow(for: active)
        return await TroveSystemIngestActions.clipText(
            rawText,
            in: active,
            titleOverride: title,
            targetFolderId: folderId,
            tags: tags,
            sourceURL: sourceURL,
            showToast: true
        )
    }

    @discardableResult
    private static func handleCapture(mode: TroveSystemIngestActions.CaptureMode, folderId: String?) async -> Bool {
        let active = WorkspaceWindowManager.shared.activeAppState
        await waitForActiveLibraryIfLoading(active)
        guard !PrivacyVaultController.shared.isPrivacyShieldActive else {
            focusMainWindow(for: active)
            return false
        }
        if mode == .clipboard {
            focusMainWindow(for: active)
        }
        let captured = await TroveSystemIngestActions.captureScreenshot(
            mode: mode,
            in: active,
            targetFolderId: folderId
        )
        if captured {
            focusMainWindow(for: active)
        }
        return captured
    }

    private static func waitForActiveLibraryIfLoading(_ appState: AppState) async {
        // On cold launch via `trove://`, `openLibrary` may still be completing asynchronously.
        var attempts = 0
        while appState.isLoadingLibrary && attempts < 60 {
            try? await Task.sleep(nanoseconds: 100_000_000)
            attempts += 1
        }
    }

    private static func focusMainWindow(for session: AppState? = nil) {
        let mgr = WorkspaceWindowManager.shared
        let targetId = session?.windowSessionId ?? mgr.activeSessionId
        if let win = mgr.window(for: targetId) {
            if win.isMiniaturized { win.deminiaturize(nil) }
            win.makeKeyAndOrderFront(nil)
            NSApp.troveActivate()
            return
        }
        if let mainWin = mgr.existingMainLibraryWindow(includeMiniaturized: true) {
            if mainWin.isMiniaturized { mainWin.deminiaturize(nil) }
            mainWin.makeKeyAndOrderFront(nil)
            NSApp.troveActivate()
            return
        }
        mgr.openWindowInvoker?(targetId)
        NSApp.troveActivate()
    }

    @discardableResult
    private static func handleOpenLibrary(rawPath: String) -> Bool {
        let expanded = (rawPath as NSString).expandingTildeInPath
        let stdURL = URL(fileURLWithPath: expanded).standardizedFileURL
        let resolvedPath = stdURL.path
        guard AppState.detectLibraryKind(resolvedPath) != nil else {
            focusMainWindow()
            WorkspaceWindowManager.shared.activeAppState.showToast(
                TroveL10n.f("deeplink.error.invalid_library", fallback: "路径不是有效的 Trove 资源库：%@", stdURL.lastPathComponent),
                severity: .warning
            )
            return false
        }

        let targetCanon = ImportPipelineController.canonicalNormalizedPath(stdURL)
        let mgr = WorkspaceWindowManager.shared
        if let existing = mgr.sessions.values.first(where: { session in
            !session.libraryPath.isEmpty
                && ImportPipelineController.canonicalNormalizedPath(URL(fileURLWithPath: session.libraryPath)) == targetCanon
        }) {
            focusMainWindow(for: existing)
            return true
        }

        let active = mgr.activeAppState
        if active.libHandle != nil && !active.libraryPath.isEmpty {
            _ = mgr.openNewWindow(libraryPath: resolvedPath)
            NSApp.troveActivate()
        } else {
            focusMainWindow(for: active)
            active.openLibrary(path: resolvedPath)
        }
        return true
    }

    @discardableResult
    private static func handleSwitchScope(name: String, argument: String?) async -> Bool {
        let active = WorkspaceWindowManager.shared.activeAppState
        await waitForActiveLibraryIfLoading(active)
        focusMainWindow(for: active)

        guard active.libHandle != nil else {
            active.showToast(
                TroveL10n.t("deeplink.error.no_library", fallback: "请先打开一个资源库"),
                severity: .warning
            )
            return false
        }

        guard let target = parseScope(name: name, argument: argument) else {
            active.showToast(
                TroveL10n.f("deeplink.error.unknown_scope", fallback: "不支持的视图范围：%@", name),
                severity: .warning
            )
            return false
        }

        if case .folder(let fid) = target, active.isFolderHiddenInLockedVault(fid) {
            active.showLockedVaultBlockedToast()
            return false
        }

        if active.lightboxItemIdx != nil {
            active.closeLightbox()
        }
        active.compareItemIndices = nil
        active.surveyItemIndices = nil
        active.setScope(target)
        return true
    }

    nonisolated static func parseScope(name: String, argument: String? = nil) -> SidebarScope? {
        let key = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let arg = argument?.trimmingCharacters(in: .whitespacesAndNewlines)
        switch key {
        case "all": return .all
        case "inbox": return .inbox
        case "unfiled": return .unfiled
        case "untagged": return .untagged
        case "missing": return .missing
        case "cloudonly", "cloud-only", "cloud_only": return .cloudOnly
        case "trash", "hidden": return .trash
        case "pick", "picked", "triagepick", "triage-pick", "triage_pick": return .triagePick
        case "reject", "rejected", "triagereject", "triage-reject", "triage_reject": return .triageReject
        case "stacks", "stack": return .stacks
        case "people", "faces": return .people
        case "moodboards", "moodboard": return .moodboards
        case "folder":
            guard let arg, !arg.isEmpty else { return nil }
            return .folder(arg)
        case "tag":
            guard let arg, !arg.isEmpty else { return nil }
            return .tag(arg)
        case "smart", "smartfolder", "smart-folder", "smart_folder":
            guard let arg, !arg.isEmpty else { return nil }
            return .smartFolder(arg)
        case "person":
            guard let arg, !arg.isEmpty else { return nil }
            return .person(arg)
        default:
            return nil
        }
    }

    private nonisolated static func parseSettingsTab(_ raw: String) -> SettingsTab? {
        switch raw {
        case "general": return .general
        case "browsing", "canvas": return .browsing
        case "intelligence", "ai": return .intelligence
        case "ingest", "capture", "watch": return .ingest
        case "mcp", "agents": return .mcp
        case "sync", "icloud": return .sync
        default: return nil
        }
    }
}
