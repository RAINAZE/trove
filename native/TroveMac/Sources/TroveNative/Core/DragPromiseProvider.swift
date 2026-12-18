import AppKit
import Foundation
import UniformTypeIdentifiers

// MARK: - Pasteboard & Transclusion Constants

enum TroveDragPasteboardType {
    static let itemId = NSPasteboard.PasteboardType("com.trove.item-id")
    static let assetURI = NSPasteboard.PasteboardType("com.trove.asset-uri")
    static let transclusionMarkdown = NSPasteboard.PasteboardType("com.trove.transclusion-markdown")
}

enum TroveTransclusionCopyFormat: String, CaseIterable, Sendable {
    case canonicalURI
    case markdown
    case obsidianCallout
    case htmlLink
}

// MARK: - Full-Modality Drag Materialization Descriptor

/// Describes how any Trove asset (managed `.trovelib`, In-Place, cloud dataless placeholder,
/// lightweight virtual payload, or Apple Photos) is lazily materialized on drop.
enum TroveAssetDragMaterialization: Sendable {
    case localDisk(URL)
    case cloudDataless(URL)
    case applePhotos(localIdentifier: String, preferredExtension: String)
    case virtualPayload(AssetPayloadRecord, sourceURL: String?)
    case fallbackPreview(URL)
}

struct TroveAssetDragDescriptor: Sendable {
    let itemId: String
    let displayName: String
    let fileExtension: String
    let utTypeIdentifier: String
    let canonicalURI: String?
    let materialization: TroveAssetDragMaterialization
    var previewPath: String? = nil

    var suggestedFileName: String {
        let base = Self.sanitizedFilenameStem(displayName, fallback: itemId)
        let ext = resolvedOutputExtension
        if ext.isEmpty { return base }
        if base.lowercased().hasSuffix(".\(ext.lowercased())") { return base }
        return "\(base).\(ext)"
    }

    var resolvedOutputExtension: String {
        switch materialization {
        case .localDisk(let url), .cloudDataless(let url):
            let ext = url.pathExtension.lowercased()
            return ext.isEmpty ? fileExtension : ext
        case .applePhotos(_, let preferredExt):
            return preferredExt.isEmpty ? (fileExtension.isEmpty ? "heic" : fileExtension) : preferredExt
        case .virtualPayload(let payload, _):
            return Self.virtualExtension(for: payload)
        case .fallbackPreview(let url):
            let ext = url.pathExtension.lowercased()
            return ext.isEmpty ? "png" : ext
        }
    }

    private static func virtualExtension(for payload: AssetPayloadRecord) -> String {
        switch payload.typedKind {
        case .palette, .designTokens:
            return "tokens.json"
        case .gradient, .easingCurve:
            return "css"
        case .promptTemplate, .markdownNote:
            return "md"
        case .codeSnippet:
            if let json = payload.bodyJson,
               let data = json.data(using: .utf8),
               let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
               let lang = (obj["codeLang"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
               !lang.isEmpty
            {
                return Self.extensionForCodeLanguage(lang)
            }
            return "txt"
        case .webBookmark, .cloudRef:
            return "webloc"
        case .comfyWorkflow, .archiveManifest:
            return "json"
        case nil:
            return "txt"
        }
    }

    private static func extensionForCodeLanguage(_ lang: String) -> String {
        switch lang {
        case "swift": return "swift"
        case "rust", "rs": return "rs"
        case "python", "py": return "py"
        case "javascript", "js": return "js"
        case "typescript", "ts": return "ts"
        case "tsx": return "tsx"
        case "jsx": return "jsx"
        case "html": return "html"
        case "css": return "css"
        case "json": return "json"
        case "yaml", "yml": return "yaml"
        case "sh", "bash", "zsh", "shell": return "sh"
        case "metal", "msl": return "metal"
        case "glsl": return "glsl"
        case "markdown", "md": return "md"
        default: return "txt"
        }
    }

    static func sanitizedFilenameStem(_ raw: String, fallback: String) -> String {
        let forbidden = CharacterSet(charactersIn: "/:\\?*\"<>|\n\r\t")
        let cleaned = raw
            .components(separatedBy: forbidden)
            .joined(separator: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.isEmpty { return fallback }
        return String(cleaned.prefix(96))
    }

    static func utTypeIdentifier(forExtension ext: String) -> String {
        let lower = ext.lowercased()
        if lower == "tokens.json" || lower == "json" {
            return UTType.json.identifier
        }
        if lower == "webloc" {
            return "com.apple.web-internet-location"
        }
        if lower == "md" {
            return UTType.plainText.identifier
        }
        if lower == "css" {
            return UTType.sourceCode.identifier
        }
        if !lower.isEmpty, let ut = UTType(filenameExtension: lower) {
            return ut.identifier
        }
        return UTType.data.identifier
    }
}

// MARK: - NSFilePromiseProvider Delegate (Zero MainActor Blocking, Self-Retained)

private final class TroveAssetFilePromiseDelegate: NSObject, NSFilePromiseProviderDelegate, @unchecked Sendable {
    private static let sharedQueue: OperationQueue = {
        let q = OperationQueue()
        q.name = "com.trove.drag.filePromise"
        q.maxConcurrentOperationCount = 4
        q.qualityOfService = .userInitiated
        return q
    }()

    let descriptor: TroveAssetDragDescriptor

    init(descriptor: TroveAssetDragDescriptor) {
        self.descriptor = descriptor
        super.init()
    }

    func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        descriptor.suggestedFileName
    }

    func operationQueue(for filePromiseProvider: NSFilePromiseProvider) -> OperationQueue {
        Self.sharedQueue
    }

    func filePromiseProvider(
        _ filePromiseProvider: NSFilePromiseProvider,
        writePromiseTo url: URL,
        completionHandler: @escaping (Error?) -> Void
    ) {
        let desc = self.descriptor
        Task.detached(priority: .userInitiated) {
            do {
                try await Self.materialize(desc, to: url)
                completionHandler(nil)
            } catch {
                completionHandler(error)
            }
        }
    }

    private static func materialize(_ desc: TroveAssetDragDescriptor, to destinationURL: URL) async throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: destinationURL.path) {
            try? fm.removeItem(at: destinationURL)
        }

        switch desc.materialization {
        case .localDisk(let srcURL), .fallbackPreview(let srcURL):
            try copyOrCloneFile(from: srcURL, to: destinationURL)

        case .cloudDataless(let cloudURL):
            try await hydrateICloudFileIfNeeded(at: cloudURL, timeoutSeconds: 30.0)
            try copyOrCloneFile(from: cloudURL, to: destinationURL)

        case .applePhotos(let localIdentifier, _):
            let stageDir = fm.temporaryDirectory.appendingPathComponent("trove-drag-photos-\(UUID().uuidString)", isDirectory: true)
            try fm.createDirectory(at: stageDir, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: stageDir) }

            let result = await ApplePhotosBridge.shared.materializeToDirectory(
                localIdentifier: localIdentifier,
                destDir: stageDir,
                version: .edited,
                allowNetwork: true
            )
            switch result {
            case .success(let exportedURL):
                try copyOrCloneFile(from: exportedURL, to: destinationURL)
            case .failure(let err):
                throw NSError(
                    domain: "TroveDragPromiseProvider",
                    code: -21,
                    userInfo: [NSLocalizedDescriptionKey: err.localizedDescription]
                )
            }

        case .virtualPayload(let payload, let sourceURL):
            let data = renderVirtualPayloadData(
                payload: payload,
                title: desc.displayName,
                canonicalURI: desc.canonicalURI,
                sourceURL: sourceURL
            )
            try data.write(to: destinationURL, options: .atomic)
        }
    }

    private static func copyOrCloneFile(from srcURL: URL, to dstURL: URL) throws {
        // Attempt zero-cost APFS clonefile(2) first when on same volume; fallback to standard copyItem.
        let rc = srcURL.path.withCString { srcC in
            dstURL.path.withCString { dstC in
                clonefile(srcC, dstC, 0)
            }
        }
        if rc == 0 {
            return
        }
        try FileManager.default.copyItem(at: srcURL, to: dstURL)
    }

    private static func hydrateICloudFileIfNeeded(at url: URL, timeoutSeconds: TimeInterval) async throws {
        let fm = FileManager.default
        if !ICloudPlatformService.isDataless(path: url.path) && fm.fileExists(atPath: url.path) {
            return
        }
        try fm.startDownloadingUbiquitousItem(at: url)
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if !ICloudPlatformService.isDataless(path: url.path) && fm.fileExists(atPath: url.path) {
                return
            }
            if let values = try? url.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey]),
               values.ubiquitousItemDownloadingStatus == .current
            {
                return
            }
            try await Task.sleep(nanoseconds: 180_000_000)
        }
        if !ICloudPlatformService.isDataless(path: url.path) && fm.fileExists(atPath: url.path) {
            return
        }
        throw NSError(
            domain: "TroveDragPromiseProvider",
            code: -22,
            userInfo: [
                NSLocalizedDescriptionKey: TroveL10n.t(
                    "drag.promise.icloud_timeout",
                    fallback: "云端素材下载超时，请在联网后重试拖出"
                )
            ]
        )
    }

    /// Renders zero-disk-pollution virtual assets into open interoperable files (W3C DTCG `.tokens.json`,
    /// `.webloc`, `.css`, `.md`, or code files) when dragged to Finder, Figma, Obsidian, or editors.
    static func renderVirtualPayloadData(
        payload: AssetPayloadRecord,
        title: String,
        canonicalURI: String?,
        sourceURL: String?
    ) -> Data {
        switch payload.typedKind {
        case .palette, .designTokens:
            if let dtcg = buildW3CDTCGPaletteJSON(payload: payload, title: title, canonicalURI: canonicalURI) {
                return dtcg
            }
            return Data(payload.bodyText.utf8)

        case .webBookmark, .cloudRef:
            let target = (sourceURL?.isEmpty == false ? sourceURL! : payload.bodyText)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let plist: [String: Any] = ["URL": target]
            if let xmlData = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0) {
                return xmlData
            }
            return Data(target.utf8)

        case .gradient:
            let css = """
            /* Trove Gradient: \(title) */
            \(canonicalURI.map { "/* Source: \($0) */\n" } ?? ""):root {
              --trove-gradient: \(payload.bodyText.trimmingCharacters(in: .whitespacesAndNewlines));
            }
            """
            return Data(css.utf8)

        case .easingCurve:
            let css = """
            /* Trove Easing Curve: \(title) */
            \(canonicalURI.map { "/* Source: \($0) */\n" } ?? ""):root {
              --trove-easing: \(payload.bodyText.trimmingCharacters(in: .whitespacesAndNewlines));
            }
            """
            return Data(css.utf8)

        case .promptTemplate, .markdownNote:
            var lines: [String] = []
            if let uri = canonicalURI, !uri.isEmpty {
                lines.append("<!-- trove-uri: \(uri) -->")
            }
            if let src = sourceURL, !src.isEmpty {
                lines.append("<!-- source: \(src) -->")
            }
            if !lines.isEmpty { lines.append("") }
            lines.append(payload.bodyText)
            return Data(lines.joined(separator: "\n").utf8)

        case .comfyWorkflow, .archiveManifest:
            if let json = payload.bodyJson, !json.isEmpty {
                return Data(json.utf8)
            }
            return Data(payload.bodyText.utf8)

        case .codeSnippet, nil:
            return Data(payload.bodyText.utf8)
        }
    }

    private static func buildW3CDTCGPaletteJSON(
        payload: AssetPayloadRecord,
        title: String,
        canonicalURI: String?
    ) -> Data? {
        // Extract hex swatches from bodyJson or bodyText into W3C Design Tokens (DTCG) format.
        var hexes: [String] = []
        if let jsonStr = payload.bodyJson,
           let data = jsonStr.data(using: .utf8),
           let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        {
            if let arr = obj["colors"] as? [String] {
                hexes.append(contentsOf: arr)
            } else if let arr = obj["colors"] as? [[String: Any]] {
                for entry in arr {
                    if let hex = entry["hex"] as? String { hexes.append(hex) }
                }
            } else if let arr = obj["swatches"] as? [[String: Any]] {
                for entry in arr {
                    if let hex = entry["hex"] as? String { hexes.append(hex) }
                }
            }
        }
        if hexes.isEmpty {
            let pattern = "#[0-9A-Fa-f]{6}(?:[0-9A-Fa-f]{2})?"
            if let re = try? NSRegularExpression(pattern: pattern) {
                let ns = payload.bodyText as NSString
                for m in re.matches(in: payload.bodyText, range: NSRange(location: 0, length: ns.length)) {
                    hexes.append(ns.substring(with: m.range).uppercased())
                }
            }
        }
        guard !hexes.isEmpty else { return nil }

        var paletteGroup: [String: Any] = [
            "$type": "color",
            "$description": canonicalURI ?? title,
        ]
        for (idx, rawHex) in hexes.enumerated() {
            let norm = rawHex.hasPrefix("#") ? rawHex.uppercased() : "#\(rawHex.uppercased())"
            paletteGroup["swatch-\(idx + 1)"] = [
                "$value": norm,
                "$type": "color",
            ]
        }
        let root: [String: Any] = [
            "trove": [
                "$description": title,
                "palette": paletteGroup,
            ]
        ]
        return try? JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys])
    }
}

// MARK: - Self-Retaining Full-Modality NSFilePromiseProvider

/// Full-modality `NSFilePromiseProvider` carrying both lazy file materialization and
/// Trove pasteboard identifiers (`com.trove.item-id`, `com.trove.asset-uri`).
final class TroveAssetFilePromiseProvider: NSFilePromiseProvider {
    private let retainedDelegate: TroveAssetFilePromiseDelegate
    let descriptor: TroveAssetDragDescriptor

    init(descriptor: TroveAssetDragDescriptor) {
        let del = TroveAssetFilePromiseDelegate(descriptor: descriptor)
        self.retainedDelegate = del
        self.descriptor = descriptor
        super.init(fileType: descriptor.utTypeIdentifier, delegate: del)
    }

    override func writableTypes(for pasteboard: NSPasteboard) -> [NSPasteboard.PasteboardType] {
        var types = super.writableTypes(for: pasteboard)
        types.append(TroveDragPasteboardType.itemId)
        if let uri = descriptor.canonicalURI, !uri.isEmpty {
            types.append(TroveDragPasteboardType.assetURI)
        }
        if case .localDisk = descriptor.materialization {
            types.append(.fileURL)
        }
        return types
    }

    override func writingOptions(
        forType type: NSPasteboard.PasteboardType,
        pasteboard: NSPasteboard
    ) -> NSPasteboard.WritingOptions {
        if type == TroveDragPasteboardType.itemId || type == TroveDragPasteboardType.assetURI || type == .fileURL {
            return []
        }
        return super.writingOptions(forType: type, pasteboard: pasteboard)
    }

    override func pasteboardPropertyList(forType type: NSPasteboard.PasteboardType) -> Any? {
        if type == TroveDragPasteboardType.itemId {
            return descriptor.itemId
        }
        if type == TroveDragPasteboardType.assetURI {
            return descriptor.canonicalURI
        }
        if type == .fileURL, case .localDisk(let url) = descriptor.materialization {
            return url.absoluteString
        }
        return super.pasteboardPropertyList(forType: type)
    }
}

// MARK: - Drag Factory & Rich Transclusion Clipboard Helpers

@MainActor
enum TroveDragPromiseFactory {
    /// Inspects an asset and produces a full-modality `TroveAssetDragDescriptor` covering
    /// managed, In-Place, cloud dataless, Apple Photos, and virtual payload assets.
    static func descriptor(forItemIdx itemIdx: UInt32, in appState: AppState) -> TroveAssetDragDescriptor? {
        guard let lib = appState.libHandle,
              let brief = lib.itemBrief(itemIdx: itemIdx)
        else { return nil }

        let detail = lib.itemDetailDict(itemIdx: itemIdx)
        let isPublic = TroveAutomationPrivacyGuard.isAssetExposedToAutomation(
            itemIdx: itemIdx,
            brief: brief,
            in: appState
        )
        let canonicalURI: String? = isPublic
            ? TroveAutomationPrivacyGuard.canonicalURIString(forItemIdx: itemIdx, in: appState)
            : nil

        let rawOrig = lib.originalPath(itemIdx: itemIdx)
        let rawThumb = lib.thumbPath(itemIdx: itemIdx)
        let ext = brief.ext.lowercased()

        let materialization: TroveAssetDragMaterialization
        if let orig = rawOrig, !orig.isEmpty {
            if let localId = ApplePhotosURI.localIdentifier(from: orig) {
                materialization = .applePhotos(localIdentifier: localId, preferredExtension: ext.isEmpty ? "heic" : ext)
            } else if ICloudPlatformService.isDataless(path: orig) {
                materialization = .cloudDataless(URL(fileURLWithPath: orig))
            } else if FileManager.default.fileExists(atPath: orig) {
                materialization = .localDisk(URL(fileURLWithPath: orig))
            } else if let payload = TroveLibraryHandle.parsePayload(from: detail) {
                materialization = .virtualPayload(payload, sourceURL: brief.url)
            } else if let thumb = rawThumb, !thumb.isEmpty, FileManager.default.fileExists(atPath: thumb) {
                materialization = .fallbackPreview(URL(fileURLWithPath: thumb))
            } else {
                return nil
            }
        } else if let payload = TroveLibraryHandle.parsePayload(from: detail) {
            materialization = .virtualPayload(payload, sourceURL: brief.url)
        } else if let thumb = rawThumb, !thumb.isEmpty, FileManager.default.fileExists(atPath: thumb) {
            materialization = .fallbackPreview(URL(fileURLWithPath: thumb))
        } else {
            return nil
        }

        let probeDesc = TroveAssetDragDescriptor(
            itemId: brief.id,
            displayName: brief.name,
            fileExtension: ext,
            utTypeIdentifier: UTType.data.identifier,
            canonicalURI: canonicalURI,
            materialization: materialization
        )
        let uti = TroveAssetDragDescriptor.utTypeIdentifier(forExtension: probeDesc.resolvedOutputExtension)
        return TroveAssetDragDescriptor(
            itemId: brief.id,
            displayName: brief.name,
            fileExtension: ext,
            utTypeIdentifier: uti,
            canonicalURI: canonicalURI,
            materialization: materialization,
            previewPath: rawThumb ?? rawOrig
        )
    }

    /// Creates a ready-to-drag `TroveAssetFilePromiseProvider` for any asset modality.
    static func makeFilePromiseProvider(itemIdx: UInt32, in appState: AppState) -> TroveAssetFilePromiseProvider? {
        guard let desc = descriptor(forItemIdx: itemIdx, in: appState) else { return nil }
        return TroveAssetFilePromiseProvider(descriptor: desc)
    }

    /// Creates `NSDraggingItem`s supporting full-modality drag-out from the main wall or spatial atlas.
    static func makeDraggingItems(
        indices: [UInt32],
        originPoint: NSPoint,
        in appState: AppState
    ) -> [NSDraggingItem] {
        let maxPreviewStack = 3
        let fallbackIcon = NSWorkspace.shared.icon(for: .image)
        var out: [NSDraggingItem] = []
        out.reserveCapacity(indices.count)

        for (i, idx) in indices.enumerated() {
            guard let provider = makeFilePromiseProvider(itemIdx: idx, in: appState) else { continue }
            let dItem = NSDraggingItem(pasteboardWriter: provider)
            let frame = NSRect(
                x: originPoint.x - 28 + CGFloat(min(i, maxPreviewStack) * 4),
                y: originPoint.y - 28 + CGFloat(min(i, maxPreviewStack) * 4),
                width: 56,
                height: 56
            )
            if i < maxPreviewStack {
                let thumb = AsyncThumbnailCache.shared.cachedImage(itemId: provider.descriptor.itemId, path: provider.descriptor.previewPath, maxPixel: 128)
                    ?? AsyncThumbnailCache.shared.cachedImage(itemId: provider.descriptor.itemId, path: provider.descriptor.previewPath, maxPixel: 256)
                    ?? UTType(provider.descriptor.utTypeIdentifier).map { NSWorkspace.shared.icon(for: $0) }
                    ?? fallbackIcon
                dItem.setDraggingFrame(frame, contents: thumb)
            } else {
                dItem.setDraggingFrame(frame, contents: nil)
            }
            out.append(dItem)
        }
        return out
    }

    /// Formats and copies a Transclusion link (`trove://a/...`, Markdown, Obsidian Callout, or HTML)
    /// to the system pasteboard for a non-private asset.
    @discardableResult
    static func copyTransclusionLink(
        itemIdx: UInt32,
        format: TroveTransclusionCopyFormat = .canonicalURI,
        in appState: AppState
    ) -> String? {
        guard let lib = appState.libHandle,
              let brief = lib.itemBrief(itemIdx: itemIdx),
              let uri = TroveAutomationPrivacyGuard.canonicalURIString(forItemIdx: itemIdx, in: appState)
        else {
            return nil
        }

        let safeName = brief.name.replacingOccurrences(of: "[", with: "\\[").replacingOccurrences(of: "]", with: "\\]")
        let formatted: String
        switch format {
        case .canonicalURI:
            formatted = uri
        case .markdown:
            formatted = "[\(safeName)](\(uri))"
        case .obsidianCallout:
            formatted = "> [!info] [\(safeName)](\(uri))"
        case .htmlLink:
            let escTitle = brief.name
                .replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;")
            formatted = "<a href=\"\(uri)\">\(escTitle)</a>"
        }

        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(formatted, forType: .string)
        pb.setString(uri, forType: TroveDragPasteboardType.assetURI)
        pb.setString("[\(safeName)](\(uri))", forType: TroveDragPasteboardType.transclusionMarkdown)
        return formatted
    }
}

// MARK: - NSUserActivity Handoff Controller (Strict Private Vault & Shield Enforcement)

/// Publishes and restores macOS Handoff `NSUserActivity` sessions for non-private asset inspection
/// and workspace browsing, automatically invalidating whenever Privacy Shield activates or a
/// Private Vault / `NO_MCP` asset is selected.
@MainActor
final class TroveHandoffController {
    static let shared = TroveHandoffController()

    static let inspectAssetActivityType = "com.trove.native.inspectAsset"
    static let browseScopeActivityType = "com.trove.native.browseScope"

    private var currentActivity: NSUserActivity?

    private init() {}

    /// Publishes an `NSUserActivity` for inspecting an asset when it is non-private; otherwise invalidates.
    func publishInspectAsset(itemIdx: UInt32, in appState: AppState) {
        guard !PrivacyVaultController.shared.isPrivacyShieldActive,
              let lib = appState.libHandle,
              let brief = lib.itemBrief(itemIdx: itemIdx),
              let canonicalURI = TroveAutomationPrivacyGuard.canonicalURIString(forItemIdx: itemIdx, in: appState)
        else {
            invalidateCurrentActivity()
            return
        }

        let libraryId = TroveAutomationPrivacyGuard.resolvedLibraryId(for: appState)
        let activity = NSUserActivity(activityType: Self.inspectAssetActivityType)
        activity.title = brief.name
        activity.isEligibleForHandoff = true
        activity.isEligibleForSearch = false
        activity.isEligibleForPublicIndexing = false
        activity.userInfo = [
            "canonicalUri": canonicalURI,
            "libraryId": libraryId,
            "assetId": brief.id,
        ]
        activity.requiredUserInfoKeys = Set(["canonicalUri", "assetId"])
        replaceActivity(activity)
    }

    /// Publishes an `NSUserActivity` for the current non-private workspace scope.
    func publishBrowseScope(scopeKey: String, displayTitle: String, in appState: AppState) {
        guard !PrivacyVaultController.shared.isPrivacyShieldActive else {
            invalidateCurrentActivity()
            return
        }
        if case .folder(let fid) = appState.scope,
           TroveAutomationPrivacyGuard.excludedFolderIds(for: appState).contains(fid)
        {
            invalidateCurrentActivity()
            return
        }

        let libraryId = TroveAutomationPrivacyGuard.resolvedLibraryId(for: appState)
        let activity = NSUserActivity(activityType: Self.browseScopeActivityType)
        activity.title = displayTitle
        activity.isEligibleForHandoff = true
        activity.isEligibleForSearch = false
        activity.isEligibleForPublicIndexing = false
        activity.userInfo = [
            "scope": scopeKey,
            "libraryId": libraryId,
        ]
        activity.requiredUserInfoKeys = Set(["scope"])
        replaceActivity(activity)
    }

    /// Immediately tears down the active Handoff advertisement (called on Privacy Shield / Vault lock).
    func invalidateCurrentActivity() {
        currentActivity?.invalidate()
        currentActivity = nil
    }

    /// Handles an incoming macOS Handoff `NSUserActivity` and routes it safely via `TroveURLSchemeRouter`.
    func handleIncomingUserActivity(_ userActivity: NSUserActivity) -> Bool {
        guard !PrivacyVaultController.shared.isPrivacyShieldActive else { return false }

        switch userActivity.activityType {
        case Self.inspectAssetActivityType:
            if let uriStr = userActivity.userInfo?["canonicalUri"] as? String,
               let url = URL(string: uriStr),
               TroveURLSchemeRouter.isTroveURL(url)
            {
                TroveURLSchemeRouter.handle(url)
                return true
            }
            if let assetId = userActivity.userInfo?["assetId"] as? String,
               !assetId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               let encoded = assetId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
               let url = URL(string: "trove://item/\(encoded)")
            {
                TroveURLSchemeRouter.handle(url)
                return true
            }
            return false

        case Self.browseScopeActivityType:
            if let scope = userActivity.userInfo?["scope"] as? String,
               !scope.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               let encoded = scope.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
               let url = URL(string: "trove://scope/\(encoded)")
            {
                TroveURLSchemeRouter.handle(url)
                return true
            }
            return false

        default:
            return false
        }
    }

    private func replaceActivity(_ next: NSUserActivity) {
        currentActivity?.invalidate()
        currentActivity = next
        next.becomeCurrent()
    }
}
