import AppKit
import Foundation

// MARK: - Strict Automation Privacy Guard (Shared by AppleScript, AppIntents, Drag & Handoff)

/// Fail-closed privacy isolation gate for every macOS automation surface (AppleScript `.sdef`,
/// `AppIntents` / Shortcuts, Handoff `NSUserActivity`, and external pasteboard URIs).
///
/// Security invariants:
/// - When Privacy Shield (`⌘⇧H`) is active, all automation queries return empty / false.
/// - Any asset residing in a Private Vault folder (or any descendant thereof), in an MCP-restricted
///   folder, or carrying `ItemPrivacyFlags.noMCP` is **unconditionally excluded**, even if the user
///   temporarily unlocked Private Vault inside the GUI.
/// - Deleted assets are never surfaced to external automation.
@MainActor
enum TroveAutomationPrivacyGuard {
    /// Resolves the canonical immutable library ID for an active `AppState` session.
    static func resolvedLibraryId(for appState: AppState) -> String {
        if let lib = appState.libHandle,
           let summary = lib.summaryDict(),
           let lid = FFIJSON.nonEmptyStr(summary, "libraryId", "library_id", "library_key")
        {
            return lid
        }
        if !appState.libraryPath.isEmpty {
            let stdPath = URL(fileURLWithPath: appState.libraryPath).standardizedFileURL.path
            if let hit = appState.recentLibraries.first(where: {
                URL(fileURLWithPath: $0.path).standardizedFileURL.path == stdPath
            }), let lid = hit.libraryId, !lid.isEmpty {
                return lid
            }
            return TrovePaths.libraryKey(for: URL(fileURLWithPath: appState.libraryPath))
        }
        return ""
    }

    /// Computes the full set of folder IDs that must NEVER be visible to external automation
    /// (Private Vault roots + all descendants + MCP-restricted folders).
    static func excludedFolderIds(for appState: AppState) -> Set<String> {
        let libKey: String? = appState.libraryPath.isEmpty
            ? nil
            : TrovePaths.libraryKey(for: URL(fileURLWithPath: appState.libraryPath))
        var roots = PrivacyVaultController.shared.vaultFolderIds(forLibraryKey: libKey)
        roots.formUnion(appState.summary.restrictedMCPFolderIds)
        guard !roots.isEmpty else { return [] }

        var expanded = roots
        func walk(_ nodes: [FolderTreeNode], ancestorExcluded: Bool) {
            for node in nodes {
                let isExcluded = ancestorExcluded || roots.contains(node.id)
                if isExcluded {
                    expanded.insert(node.id)
                }
                if !node.children.isEmpty {
                    walk(node.children, ancestorExcluded: isExcluded)
                }
            }
        }
        walk(appState.summary.folderTree, ancestorExcluded: false)
        return expanded
    }

    /// Returns true strictly when an asset is safe to expose to AppleScript / Shortcuts / Handoff.
    static func isAssetExposedToAutomation(
        itemIdx: UInt32,
        brief: ItemBrief? = nil,
        excludedFolders: Set<String>? = nil,
        in appState: AppState
    ) -> Bool {
        guard !PrivacyVaultController.shared.isPrivacyShieldActive else { return false }
        guard let lib = appState.libHandle else { return false }
        guard !appState.isItemHiddenInLockedVault(itemIdx: itemIdx) else { return false }

        let resolvedBrief = brief ?? lib.itemBrief(itemIdx: itemIdx)
        guard let resolvedBrief else { return false }
        if resolvedBrief.isDeleted == true { return false }
        if resolvedBrief.parsedPrivacyFlags.contains(.noMCP) { return false }

        let blocked = excludedFolders ?? excludedFolderIds(for: appState)
        if !blocked.isEmpty, resolvedBrief.folders.contains(where: { blocked.contains($0) }) {
            return false
        }
        return true
    }

    /// Builds a Canonical URI (`trove://a/<libraryId>/<assetId>[?sha256=<hex16>]`) for a visible asset,
    /// returning `nil` if the asset is private, deleted, or missing.
    static func canonicalURIString(
        forItemIdx itemIdx: UInt32,
        in appState: AppState
    ) -> String? {
        guard let lib = appState.libHandle,
              let brief = lib.itemBrief(itemIdx: itemIdx),
              isAssetExposedToAutomation(itemIdx: itemIdx, brief: brief, in: appState)
        else { return nil }
        let libraryId = resolvedLibraryId(for: appState)
        let sha = extractSHA256Hex(lib: lib, itemIdx: itemIdx)
        return TroveCanonicalURI.buildString(
            libraryId: libraryId,
            assetId: brief.id,
            sha256Hex: sha
        )
    }

    static func extractSHA256Hex(lib: TroveLibraryHandle, itemIdx: UInt32) -> String? {
        guard let detail = lib.itemDetailDict(itemIdx: itemIdx) else { return nil }
        return FFIJSON.nonEmptyStr(detail, "contentSha256", "content_sha256", "sha256", "sha256Hex")
    }
}

// MARK: - Scriptable Asset Model (`Trove.sdef` -> `asset` / `TrAs`)

/// Read-only Cocoa Scripting proxy representing a single non-private Trove asset.
@objc(TroveScriptableAsset)
final class TroveScriptableAsset: NSObject {
    @objc let assetId: String
    @objc let name: String
    @objc let ext: String
    @objc let canonicalURI: String
    @objc let filePath: String
    @objc let tags: [String]
    @objc let rating: Int
    @objc let annotation: String
    @objc let sourceURL: String
    @objc let sha256Hex: String
    @objc let width: Int
    @objc let height: Int

    init(
        assetId: String,
        name: String,
        ext: String,
        canonicalURI: String,
        filePath: String,
        tags: [String],
        rating: Int,
        annotation: String,
        sourceURL: String,
        sha256Hex: String,
        width: Int,
        height: Int
    ) {
        self.assetId = assetId
        self.name = name
        self.ext = ext
        self.canonicalURI = canonicalURI
        self.filePath = filePath
        self.tags = tags
        self.rating = rating
        self.annotation = annotation
        self.sourceURL = sourceURL
        self.sha256Hex = sha256Hex
        self.width = width
        self.height = height
        super.init()
    }

    override var objectSpecifier: NSScriptObjectSpecifier? {
        guard let appDesc = NSApplication.shared.classDescription as? NSScriptClassDescription else {
            return nil
        }
        return NSUniqueIDSpecifier(
            containerClassDescription: appDesc,
            containerSpecifier: nil,
            key: "troveScriptableAssets",
            uniqueID: assetId
        )
    }

    func toJSONDictionary() -> [String: Any] {
        var dict: [String: Any] = [
            "id": assetId,
            "name": name,
            "ext": ext,
            "canonicalUri": canonicalURI,
            "tags": tags,
            "star": rating,
            "width": width,
            "height": height,
        ]
        if !filePath.isEmpty { dict["path"] = filePath }
        if !annotation.isEmpty { dict["annotation"] = annotation }
        if !sourceURL.isEmpty { dict["url"] = sourceURL }
        if !sha256Hex.isEmpty { dict["sha256"] = sha256Hex }
        return dict
    }

    @MainActor
    static func snapshot(
        itemIdx: UInt32,
        libraryId: String,
        excludedFolders: Set<String>,
        in appState: AppState
    ) -> TroveScriptableAsset? {
        guard let lib = appState.libHandle,
              let brief = lib.itemBrief(itemIdx: itemIdx),
              TroveAutomationPrivacyGuard.isAssetExposedToAutomation(
                  itemIdx: itemIdx,
                  brief: brief,
                  excludedFolders: excludedFolders,
                  in: appState
              )
        else { return nil }

        let sha = TroveAutomationPrivacyGuard.extractSHA256Hex(lib: lib, itemIdx: itemIdx) ?? ""
        let uri = TroveCanonicalURI.buildString(
            libraryId: libraryId,
            assetId: brief.id,
            sha256Hex: sha.isEmpty ? nil : sha
        )
        let rawOrig = lib.originalPath(itemIdx: itemIdx) ?? ""
        let safePath: String
        if !rawOrig.isEmpty,
           !ApplePhotosURI.isApplePhotosPath(rawOrig),
           !ICloudPlatformService.isDataless(path: rawOrig)
        {
            safePath = rawOrig
        } else {
            safePath = ""
        }

        return TroveScriptableAsset(
            assetId: brief.id,
            name: brief.name,
            ext: brief.ext.lowercased(),
            canonicalURI: uri,
            filePath: safePath,
            tags: brief.tags,
            rating: brief.star ?? 0,
            annotation: brief.annotation ?? "",
            sourceURL: brief.url ?? "",
            sha256Hex: sha,
            width: Int((brief.width ?? 0).rounded()),
            height: Int((brief.height ?? 0).rounded())
        )
    }
}

// MARK: - Core Query Engine Shared by AppleScript & AppIntents

@MainActor
enum TroveAppleScriptRuntime {
    static let maxScriptSearchLimit = 200
    static let defaultScriptSearchLimit = 50

    static func searchVisibleAssets(
        query: String?,
        tag: String?,
        ext: String?,
        limit: Int
    ) -> [TroveScriptableAsset] {
        guard !PrivacyVaultController.shared.isPrivacyShieldActive else { return [] }
        let appState = WorkspaceWindowManager.shared.activeAppState
        guard let lib = appState.libHandle else { return [] }

        let cleanQ = query?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanTag = tag?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanExt = ext?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let clampedLimit = max(1, min(limit, maxScriptSearchLimit))

        guard let qh = lib.runQueryV2(
            q: (cleanQ?.isEmpty == false) ? cleanQ : nil,
            folder: nil,
            tag: (cleanTag?.isEmpty == false) ? cleanTag : nil,
            ext: (cleanExt?.isEmpty == false) ? cleanExt : nil,
            sort: "btime_desc",
            includeDeleted: false,
            deletedOnly: false
        ) else {
            return []
        }

        let libraryId = TroveAutomationPrivacyGuard.resolvedLibraryId(for: appState)
        let blockedFolders = TroveAutomationPrivacyGuard.excludedFolderIds(for: appState)
        let total = qh.total
        var results: [TroveScriptableAsset] = []
        results.reserveCapacity(min(clampedLimit, total))

        // Over-scan bounded window so Private Vault filtering never starves the requested limit.
        let scanCap = min(total, max(clampedLimit * 4, 400))
        for pos in 0..<scanCap {
            if results.count >= clampedLimit { break }
            guard let itemIdx = qh.itemIdx(at: pos) else { continue }
            if let snap = TroveScriptableAsset.snapshot(
                itemIdx: itemIdx,
                libraryId: libraryId,
                excludedFolders: blockedFolders,
                in: appState
            ) {
                results.append(snap)
            }
        }
        return results
    }

    static func assetById(_ assetId: String) -> TroveScriptableAsset? {
        let cleanId = assetId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanId.isEmpty, !PrivacyVaultController.shared.isPrivacyShieldActive else { return nil }
        let appState = WorkspaceWindowManager.shared.activeAppState
        guard let idx = appState.itemIndex(forItemId: cleanId) else { return nil }
        let libraryId = TroveAutomationPrivacyGuard.resolvedLibraryId(for: appState)
        let blockedFolders = TroveAutomationPrivacyGuard.excludedFolderIds(for: appState)
        return TroveScriptableAsset.snapshot(
            itemIdx: idx,
            libraryId: libraryId,
            excludedFolders: blockedFolders,
            in: appState
        )
    }
}

// MARK: - NSApplication Key-Value Coding Extensions for `Trove.sdef`

extension NSApplication {
    @objc var troveIsPrivacyShieldActive: Bool {
        MainActor.assumeIsolated {
            PrivacyVaultController.shared.isPrivacyShieldActive
        }
    }

    @objc var troveActiveLibraryName: String {
        MainActor.assumeIsolated {
            guard !PrivacyVaultController.shared.isPrivacyShieldActive else { return "" }
            let st = WorkspaceWindowManager.shared.activeAppState
            return st.libHandle != nil ? st.libraryName : ""
        }
    }

    @objc var troveActiveLibraryPath: String {
        MainActor.assumeIsolated {
            guard !PrivacyVaultController.shared.isPrivacyShieldActive else { return "" }
            let st = WorkspaceWindowManager.shared.activeAppState
            return st.libHandle != nil ? st.libraryPath : ""
        }
    }

    @objc var troveActiveLibraryId: String {
        MainActor.assumeIsolated {
            guard !PrivacyVaultController.shared.isPrivacyShieldActive else { return "" }
            let st = WorkspaceWindowManager.shared.activeAppState
            return st.libHandle != nil ? TroveAutomationPrivacyGuard.resolvedLibraryId(for: st) : ""
        }
    }

    @objc var troveVisibleAssetCount: Int {
        MainActor.assumeIsolated {
            guard !PrivacyVaultController.shared.isPrivacyShieldActive else { return 0 }
            let st = WorkspaceWindowManager.shared.activeAppState
            guard st.libHandle != nil else { return 0 }
            let blocked = TroveAutomationPrivacyGuard.excludedFolderIds(for: st)
            if blocked.isEmpty {
                return st.summary.aliveCount
            }
            // Conservative bounded visible count excluding Private Vault folders.
            return TroveAppleScriptRuntime.searchVisibleAssets(query: nil, tag: nil, ext: nil, limit: TroveAppleScriptRuntime.maxScriptSearchLimit).count
        }
    }

    @objc var troveSelectedAssetIds: [String] {
        MainActor.assumeIsolated {
            guard !PrivacyVaultController.shared.isPrivacyShieldActive else { return [] }
            let st = WorkspaceWindowManager.shared.activeAppState
            guard let lib = st.libHandle else { return [] }
            let blocked = TroveAutomationPrivacyGuard.excludedFolderIds(for: st)
            var out: [String] = []
            for idx in st.selectedItemIndices.sorted() {
                if let brief = lib.itemBrief(itemIdx: idx),
                   TroveAutomationPrivacyGuard.isAssetExposedToAutomation(
                       itemIdx: idx,
                       brief: brief,
                       excludedFolders: blocked,
                       in: st
                   )
                {
                    out.append(brief.id)
                }
            }
            return out
        }
    }

    @objc var troveSelectedCanonicalURIs: [String] {
        MainActor.assumeIsolated {
            guard !PrivacyVaultController.shared.isPrivacyShieldActive else { return [] }
            let st = WorkspaceWindowManager.shared.activeAppState
            guard let lib = st.libHandle else { return [] }
            let libraryId = TroveAutomationPrivacyGuard.resolvedLibraryId(for: st)
            let blocked = TroveAutomationPrivacyGuard.excludedFolderIds(for: st)
            var out: [String] = []
            for idx in st.selectedItemIndices.sorted() {
                if let brief = lib.itemBrief(itemIdx: idx),
                   TroveAutomationPrivacyGuard.isAssetExposedToAutomation(
                       itemIdx: idx,
                       brief: brief,
                       excludedFolders: blocked,
                       in: st
                   )
                {
                    let sha = TroveAutomationPrivacyGuard.extractSHA256Hex(lib: lib, itemIdx: idx)
                    out.append(TroveCanonicalURI.buildString(libraryId: libraryId, assetId: brief.id, sha256Hex: sha))
                }
            }
            return out
        }
    }

    /// Bounded read-only view of visible assets (`every asset` / `asset id "..."`).
    @objc var troveScriptableAssets: [TroveScriptableAsset] {
        MainActor.assumeIsolated {
            TroveAppleScriptRuntime.searchVisibleAssets(
                query: nil,
                tag: nil,
                ext: nil,
                limit: TroveAppleScriptRuntime.maxScriptSearchLimit
            )
        }
    }

    @objc(valueInTroveScriptableAssetsWithUniqueID:)
    func valueInTroveScriptableAssets(withUniqueID uniqueID: String) -> TroveScriptableAsset? {
        MainActor.assumeIsolated {
            TroveAppleScriptRuntime.assetById(uniqueID)
        }
    }
}

// MARK: - NSScriptCommand Subclasses (`Trove.sdef` Commands)

@objc(TroveSearchAssetsScriptCommand)
final class TroveSearchAssetsScriptCommand: NSScriptCommand {
    override func performDefaultImplementation() -> Any? {
        MainActor.assumeIsolated {
            let query = directParameter as? String
            let limit = (evaluatedArguments?["limit"] as? NSNumber)?.intValue
                ?? TroveAppleScriptRuntime.defaultScriptSearchLimit
            let tag = evaluatedArguments?["tag"] as? String
            let ext = evaluatedArguments?["ext"] as? String
            return TroveAppleScriptRuntime.searchVisibleAssets(query: query, tag: tag, ext: ext, limit: limit)
        }
    }
}

@objc(TroveQueryAssetsJSONScriptCommand)
final class TroveQueryAssetsJSONScriptCommand: NSScriptCommand {
    override func performDefaultImplementation() -> Any? {
        MainActor.assumeIsolated {
            let st = WorkspaceWindowManager.shared.activeAppState
            let shield = PrivacyVaultController.shared.isPrivacyShieldActive
            let query = directParameter as? String
            let limit = (evaluatedArguments?["limit"] as? NSNumber)?.intValue
                ?? TroveAppleScriptRuntime.defaultScriptSearchLimit
            let tag = evaluatedArguments?["tag"] as? String
            let ext = evaluatedArguments?["ext"] as? String

            let items = shield
                ? []
                : TroveAppleScriptRuntime.searchVisibleAssets(query: query, tag: tag, ext: ext, limit: limit)
            let payload: [String: Any] = [
                "schemaVersion": 1,
                "ok": !shield && st.libHandle != nil,
                "privacySafe": true,
                "libraryId": shield ? "" : TroveAutomationPrivacyGuard.resolvedLibraryId(for: st),
                "libraryName": shield ? "" : (st.libHandle != nil ? st.libraryName : ""),
                "returned": items.count,
                "items": items.map { $0.toJSONDictionary() },
            ]
            return FFIJSON.encode(payload, context: "AppleScript.queryAssetsJSON") ?? "{\"schemaVersion\":1,\"ok\":false,\"items\":[]}"
        }
    }
}

@objc(TroveRevealAssetScriptCommand)
final class TroveRevealAssetScriptCommand: NSScriptCommand {
    override func performDefaultImplementation() -> Any? {
        MainActor.assumeIsolated {
            guard !PrivacyVaultController.shared.isPrivacyShieldActive else { return NSNumber(value: false) }
            guard let raw = (directParameter as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty
            else {
                return NSNumber(value: false)
            }
            let openLightbox = (evaluatedArguments?["openLightbox"] as? NSNumber)?.boolValue ?? true

            if raw.lowercased().hasPrefix("trove://"), let url = URL(string: raw) {
                TroveURLSchemeRouter.handle(url)
                return NSNumber(value: true)
            }

            let st = WorkspaceWindowManager.shared.activeAppState
            guard let idx = st.itemIndex(forItemId: raw),
                  TroveAutomationPrivacyGuard.isAssetExposedToAutomation(itemIdx: idx, in: st)
            else {
                return NSNumber(value: false)
            }
            TroveSystemIngestActions.focusMainWindow(for: st)
            st.compareItemIndices = nil
            st.surveyItemIndices = nil
            st.revealAndSelectItem(itemId: raw)
            if openLightbox {
                st.openLightbox(itemIdx: idx)
            }
            return NSNumber(value: true)
        }
    }
}

@objc(TroveCanonicalURIScriptCommand)
final class TroveCanonicalURIScriptCommand: NSScriptCommand {
    override func performDefaultImplementation() -> Any? {
        MainActor.assumeIsolated {
            guard !PrivacyVaultController.shared.isPrivacyShieldActive else { return "" }
            let st = WorkspaceWindowManager.shared.activeAppState
            let explicitId = (directParameter as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)

            let targetIdx: UInt32?
            if let explicitId, !explicitId.isEmpty {
                targetIdx = st.itemIndex(forItemId: explicitId)
            } else {
                targetIdx = st.primarySelectedIndex ?? st.selectedItemIndices.first
            }
            guard let idx = targetIdx else { return "" }
            return TroveAutomationPrivacyGuard.canonicalURIString(forItemIdx: idx, in: st) ?? ""
        }
    }
}

@objc(TroveCollectURLScriptCommand)
final class TroveCollectURLScriptCommand: NSScriptCommand {
    override func performDefaultImplementation() -> Any? {
        MainActor.assumeIsolated {
            guard !PrivacyVaultController.shared.isPrivacyShieldActive else { return NSNumber(value: false) }
            let st = WorkspaceWindowManager.shared.activeAppState
            guard st.libHandle != nil, st.isWritable else { return NSNumber(value: false) }
            guard let rawURL = (directParameter as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  TroveSystemIngestActions.validatedRemoteHTTPURL(from: rawURL) != nil
            else {
                return NSNumber(value: false)
            }
            let tags = evaluatedArguments?["tags"] as? [String]
            let folderId = (evaluatedArguments?["folderId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let folderId, !folderId.isEmpty,
               TroveAutomationPrivacyGuard.excludedFolderIds(for: st).contains(folderId)
            {
                return NSNumber(value: false)
            }

            Task { @MainActor in
                _ = await TroveSystemIngestActions.collectRemoteURL(
                    rawURL,
                    in: st,
                    targetFolderId: (folderId?.isEmpty == false) ? folderId : nil,
                    tags: tags,
                    showToast: true
                )
            }
            return NSNumber(value: true)
        }
    }
}

@objc(TroveClipTextScriptCommand)
final class TroveClipTextScriptCommand: NSScriptCommand {
    override func performDefaultImplementation() -> Any? {
        MainActor.assumeIsolated {
            guard !PrivacyVaultController.shared.isPrivacyShieldActive else { return NSNumber(value: false) }
            let st = WorkspaceWindowManager.shared.activeAppState
            guard st.libHandle != nil, st.isWritable else { return NSNumber(value: false) }
            guard let rawText = (directParameter as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawText.isEmpty,
                  rawText.utf8.count <= TroveSystemIngestActions.maxClippedTextBytes
            else {
                return NSNumber(value: false)
            }
            let title = (evaluatedArguments?["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let tags = (evaluatedArguments?["tags"] as? [String]) ?? []
            let sourceUrl = (evaluatedArguments?["sourceUrl"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let folderId = (evaluatedArguments?["folderId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let folderId, !folderId.isEmpty,
               TroveAutomationPrivacyGuard.excludedFolderIds(for: st).contains(folderId)
            {
                return NSNumber(value: false)
            }
            if let sourceUrl, !sourceUrl.isEmpty,
               TroveSystemIngestActions.validatedRemoteHTTPURL(from: sourceUrl) == nil
            {
                return NSNumber(value: false)
            }

            Task { @MainActor in
                _ = await TroveSystemIngestActions.clipText(
                    rawText,
                    in: st,
                    titleOverride: (title?.isEmpty == false) ? title : nil,
                    targetFolderId: (folderId?.isEmpty == false) ? folderId : nil,
                    tags: tags,
                    sourceURL: (sourceUrl?.isEmpty == false) ? sourceUrl : nil,
                    showToast: true
                )
            }
            return NSNumber(value: true)
        }
    }
}
