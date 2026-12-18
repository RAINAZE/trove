import AppKit
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Zero-focus-hijack bidirectional clipboard engine for TroveMac Native:
/// - AppKit Responder Chain focus guards (text inputs keep native copy/paste/undo/redo)
/// - `⌘V` 4-tier paste-to-library (P1 local fileURL + self-paste guard -> P2 raster + TIFF->PNG ICC -> P3 SVG/PDF -> P4 HTTP(S) URL)
/// - `⌘C` multi-representation copy for external design tools (never writes plain path `.string`, lazy DataProvider capped at 4096px)
/// - Full dependency injection of `NSPasteboard` so tests never pollute `NSPasteboard.general`.
enum ClipboardService {
    static let sourceLibraryKeyType = NSPasteboard.PasteboardType("com.trove.source-library-key")
    static let itemIdType = NSPasteboard.PasteboardType("com.trove.item-id")
    static let svgType = NSPasteboard.PasteboardType("public.svg-image")
    static let webpType = NSPasteboard.PasteboardType("org.webmproject.webp")
    static let heicType = NSPasteboard.PasteboardType("public.heic")
    static let jpegType = NSPasteboard.PasteboardType("public.jpeg")
    static let gifType = NSPasteboard.PasteboardType("com.compuserve.gif")
    static let urlType = NSPasteboard.PasteboardType("public.url")
    static let chromiumSourceURLType = NSPasteboard.PasteboardType("org.chromium.source-url")

    static let maxDirectPNGBytes: Int = 15 * 1024 * 1024
    static let maxLazyImageBytes: Int = 50 * 1024 * 1024
    static let maxLazyLongEdgePx: Int = 4096
    static let maxSVGBytes: Int = 10 * 1024 * 1024

    private static let staticRasterCopyExts: Set<String> = [
        "png", "jpg", "jpeg", "webp", "heic", "heif", "gif", "bmp", "tif", "tiff", "avif", "jxl",
    ]

    @MainActor
    private static var retainedProviders: [ObjectIdentifier: LazyImagePasteboardProvider] = [:]

    // MARK: - Focus Guard (Zero Text-Input Hijacking)

    @MainActor
    static func isTextInputFirstResponder(in window: NSWindow? = nil) -> Bool {
        let targetWindow = window ?? NSApp?.keyWindow ?? NSApp?.mainWindow
        return isTextInputResponder(targetWindow?.firstResponder)
    }

    @MainActor
    static func isTextInputResponder(_ responder: NSResponder?) -> Bool {
        guard let responder else { return false }
        // Explicitly exclude non-text Trove library surfaces.
        if responder is WallDocumentView
            || responder is MetalWallHostView
            || responder is NativeListTableHostView
            || responder is NSTableView
        {
            return false
        }
        if responder is NSTextView {
            return true
        }
        if let tf = responder as? NSTextField {
            return tf.isEditable || tf.isSelectable
        }
        if responder is NSText {
            return true
        }
        if responder is NSTextInputClient {
            return true
        }
        return false
    }

    /// Routes `⌘Z` to the focused text input's native undo manager when a text editor has focus;
    /// otherwise performs Trove library undo.
    @MainActor
    @discardableResult
    static func handleUndoCommand(appState: AppState, window: NSWindow? = nil) -> Bool {
        if isTextInputFirstResponder(in: window) {
            let targetWin = window ?? NSApp?.keyWindow ?? NSApp?.mainWindow
            if let tv = targetWin?.firstResponder as? NSTextView, let um = tv.undoManager {
                if um.canUndo { um.undo() }
                return true
            }
            if let fr = targetWin?.firstResponder, fr.tryToPerform(Selector(("undo:")), with: nil) {
                return true
            }
            NSApp?.sendAction(Selector(("undo:")), to: nil, from: nil)
            return true
        }
        guard appState.libHandle != nil else { return false }
        appState.undoLast()
        return true
    }

    /// Routes `⇧⌘Z` to the focused text input's native redo manager when a text editor has focus.
    @MainActor
    @discardableResult
    static func handleRedoCommand(appState: AppState, window: NSWindow? = nil) -> Bool {
        if isTextInputFirstResponder(in: window) {
            let targetWin = window ?? NSApp?.keyWindow ?? NSApp?.mainWindow
            if let tv = targetWin?.firstResponder as? NSTextView, let um = tv.undoManager {
                if um.canRedo { um.redo() }
                return true
            }
            if let fr = targetWin?.firstResponder, fr.tryToPerform(Selector(("redo:")), with: nil) {
                return true
            }
            NSApp?.sendAction(Selector(("redo:")), to: nil, from: nil)
            return true
        }
        return false
    }

    // MARK: - Validation Helpers

    @MainActor
    static func canCopy(from appState: AppState) -> Bool {
        guard !PrivacyVaultController.shared.isPrivacyShieldActive else { return false }
        guard appState.libHandle != nil else { return false }
        return !appState.selectedItemIndices.isEmpty || appState.primarySelectedIndex != nil
    }

    private static let maxPlainTextPasteBytes = 262_144

    @MainActor
    static func canPaste(from pasteboard: NSPasteboard = .general) -> Bool {
        guard !PrivacyVaultController.shared.isPrivacyShieldActive else { return false }
        let types = Set(pasteboard.types ?? [])
        let directTypes: [NSPasteboard.PasteboardType] = [
            .fileURL, .png, heicType, jpegType, gifType, webpType, .tiff, svgType, .pdf, urlType,
        ]
        if directTypes.contains(where: { types.contains($0) }) {
            return true
        }
        if types.contains(.string), let str = pasteboard.string(forType: .string) {
            if extractSVGFromPlainText(str) != nil || extractValidRemoteHTTPURL(str) != nil {
                return true
            }
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty && trimmed.utf8.count <= maxPlainTextPasteBytes {
                return true
            }
        }
        return false
    }

    // MARK: - Copy to External Design Tools (⌘C)

    @MainActor
    @discardableResult
    static func copySelection(
        from appState: AppState,
        itemIndices: [UInt32]? = nil,
        pasteboard: NSPasteboard = .general,
        showToast: Bool = true
    ) -> ClipboardCopyResult {
        guard !PrivacyVaultController.shared.isPrivacyShieldActive else {
            return ClipboardCopyResult(copiedCount: 0, wroteImageRepresentation: false, wroteSVG: false, wrotePDF: false, message: nil)
        }
        guard let lib = appState.libHandle else {
            return ClipboardCopyResult(copiedCount: 0, wroteImageRepresentation: false, wroteSVG: false, wrotePDF: false, message: nil)
        }
        let ordered: [UInt32]
        if let explicit = itemIndices, !explicit.isEmpty {
            ordered = explicit
        } else if !appState.selectedItemIndices.isEmpty {
            ordered = appState.orderedSelectedIndices()
        } else if let primary = appState.primarySelectedIndex {
            ordered = [primary]
        } else {
            return ClipboardCopyResult(copiedCount: 0, wroteImageRepresentation: false, wroteSVG: false, wrotePDF: false, message: nil)
        }

        let libraryKey = appState.libraryPath.isEmpty
            ? ""
            : TrovePaths.libraryKey(for: URL(fileURLWithPath: appState.libraryPath))
        let fm = FileManager.default

        struct ResolvedCopyItem {
            let idx: UInt32
            let itemId: String
            let fileURL: URL
            let thumbPath: String?
            let ext: String
            let fileSize: Int
        }

        struct VirtualCopyPayload {
            let url: URL?
            let text: String
            let name: String
        }

        struct ApplePhotosCopyCandidate {
            let itemId: String
            let localId: String
            let name: String
        }

        var resolved: [ResolvedCopyItem] = []
        var datalessIds: [String] = []
        var virtualPayloads: [VirtualCopyPayload] = []
        var applePhotosCandidates: [ApplePhotosCopyCandidate] = []
        resolved.reserveCapacity(ordered.count)
        for idx in ordered {
            let brief = lib.itemBrief(itemIdx: idx)
            let origPath = lib.originalPath(itemIdx: idx)
            let isVirtual = (brief?.representation?.lowercased() == "virtual")
            if isVirtual {
                let detail = lib.itemDetailDict(itemIdx: idx)
                let rawURLStr = (detail?["payloadUrl"] as? String)
                    ?? (detail?["payload_url"] as? String)
                    ?? (detail?["url"] as? String)
                    ?? brief?.url
                    ?? ""
                let cleanURLStr = rawURLStr.trimmingCharacters(in: .whitespacesAndNewlines)
                let parsedURL = cleanURLStr.isEmpty ? nil : URL(string: cleanURLStr)
                let rawText = (detail?["payloadText"] as? String)
                    ?? (detail?["payload_text"] as? String)
                    ?? (detail?["text"] as? String)
                    ?? (detail?["annotation"] as? String)
                    ?? brief?.annotation
                    ?? ""
                let cleanText = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
                let payloadString = !cleanText.isEmpty ? cleanText : (!cleanURLStr.isEmpty ? cleanURLStr : (brief?.name ?? ""))
                if !payloadString.isEmpty {
                    virtualPayloads.append(VirtualCopyPayload(
                        url: parsedURL,
                        text: payloadString,
                        name: brief?.name ?? "虚拟资产"
                    ))
                }
                continue
            }
            if let op = origPath, ApplePhotosURI.isApplePhotosPath(op),
               let localId = ApplePhotosURI.localIdentifier(from: op)
            {
                applePhotosCandidates.append(ApplePhotosCopyCandidate(
                    itemId: lib.itemId(itemIdx: idx) ?? "",
                    localId: localId,
                    name: brief?.name ?? "Apple 照片"
                ))
                continue
            }
            guard let path = origPath ?? lib.thumbPath(itemIdx: idx),
                  !path.isEmpty
            else { continue }
            // Download-storm Gate 7: NEVER synchronously read SF_DATALESS / .icloud files on MainActor.
            if ICloudPlatformService.isDataless(path: path) {
                if let iid = lib.itemId(itemIdx: idx), !iid.isEmpty {
                    datalessIds.append(iid)
                }
                continue
            }
            guard fm.fileExists(atPath: path) else { continue }
            let url = URL(fileURLWithPath: path)
            let attrs = try? fm.attributesOfItem(atPath: path)
            let size = (attrs?[.size] as? NSNumber)?.intValue ?? 0
            resolved.append(ResolvedCopyItem(
                idx: idx,
                itemId: lib.itemId(itemIdx: idx) ?? "",
                fileURL: url,
                thumbPath: lib.thumbPath(itemIdx: idx),
                ext: url.pathExtension.lowercased(),
                fileSize: size
            ))
        }

        if resolved.isEmpty && !virtualPayloads.isEmpty {
            let pbKey = ObjectIdentifier(pasteboard)
            retainedProviders.removeValue(forKey: pbKey)
            pasteboard.clearContents()
            let pbItem = NSPasteboardItem()
            let combinedText = virtualPayloads.map(\.text).joined(separator: "\n")
            pbItem.setString(combinedText, forType: .string)
            if virtualPayloads.count == 1, let u = virtualPayloads[0].url {
                pbItem.setString(u.absoluteString, forType: .URL)
            }
            if !libraryKey.isEmpty {
                pbItem.setString(libraryKey, forType: sourceLibraryKeyType)
            }
            pasteboard.writeObjects([pbItem])
            let msg = virtualPayloads.count == 1
                ? "已复制虚拟资产「\(virtualPayloads[0].name)」到剪贴板"
                : "已复制 \(virtualPayloads.count) 项虚拟资产内容到剪贴板"
            if showToast { appState.showToast(msg) }
            return ClipboardCopyResult(copiedCount: virtualPayloads.count, wroteImageRepresentation: false, wroteSVG: false, wrotePDF: false, message: msg)
        }

        if resolved.isEmpty && !applePhotosCandidates.isEmpty {
            let candidates = applePhotosCandidates
            let stagingDir = TrovePaths.applePhotosStagingDir()
                .appendingPathComponent("clipboard-\(UUID().uuidString.prefix(8))", isDirectory: true)
            let msg = candidates.count == 1
                ? "正在从 Apple 照片准备复制「\(candidates[0].name)」…"
                : "正在从 Apple 照片准备复制 \(candidates.count) 项…"
            if showToast { appState.showToast(msg) }
            Task { @MainActor [weak appState] in
                try? FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
                var stagedURLs: [URL] = []
                for cand in candidates {
                    let res = await ApplePhotosBridge.shared.materializeToDirectory(
                        localIdentifier: cand.localId,
                        destDir: stagingDir,
                        version: .edited,
                        allowNetwork: true
                    )
                    if case .success(let fileURL) = res {
                        stagedURLs.append(fileURL)
                    }
                }
                guard !stagedURLs.isEmpty else {
                    if showToast {
                        appState?.showToast("无法从 Apple 照片提取原文件（可能位于 iCloud 且网络不可用）", severity: .warning)
                    }
                    return
                }
                let pbKey = ObjectIdentifier(pasteboard)
                self.retainedProviders.removeValue(forKey: pbKey)
                pasteboard.clearContents()
                if stagedURLs.count == 1, let singleURL = stagedURLs.first {
                    let pbItem = NSPasteboardItem()
                    pbItem.setString(singleURL.absoluteString, forType: .fileURL)
                    if !libraryKey.isEmpty {
                        pbItem.setString(libraryKey, forType: self.sourceLibraryKeyType)
                    }
                    if let data = try? Data(contentsOf: singleURL, options: .mappedIfSafe),
                       let img = NSImage(data: data),
                       let tiff = img.tiffRepresentation,
                       let rep = NSBitmapImageRep(data: tiff),
                       let png = rep.representation(using: .png, properties: [:])
                    {
                        pbItem.setData(png, forType: .png)
                    }
                    pasteboard.writeObjects([pbItem])
                } else {
                    var items: [NSPasteboardItem] = []
                    for (idx, u) in stagedURLs.enumerated() {
                        let pbItem = NSPasteboardItem()
                        pbItem.setString(u.absoluteString, forType: .fileURL)
                        if idx == 0 && !libraryKey.isEmpty {
                            pbItem.setString(libraryKey, forType: self.sourceLibraryKeyType)
                        }
                        items.append(pbItem)
                    }
                    pasteboard.writeObjects(items)
                }
                if showToast {
                    appState?.showToast("已复制 \(stagedURLs.count) 项 Apple 照片到剪贴板")
                }
            }
            return ClipboardCopyResult(copiedCount: candidates.count, wroteImageRepresentation: false, wroteSVG: false, wrotePDF: false, message: msg)
        }

        if resolved.isEmpty && !datalessIds.isEmpty {
            let msg = "所选 \(datalessIds.count) 项素材仅在 iCloud，已开始按需下载，完成后请再按 ⌘C 复制"
            if showToast { appState.showToast(msg) }
            let idsToHydrate = datalessIds
            Task { @MainActor [weak appState] in
                guard let appState else { return }
                _ = await appState.hydrateItems(ids: idsToHydrate)
            }
            return ClipboardCopyResult(copiedCount: 0, wroteImageRepresentation: false, wroteSVG: false, wrotePDF: false, message: msg)
        }

        guard !resolved.isEmpty else {
            let msg = "所选素材原文件缺失，无法复制"
            if showToast { appState.showToast(msg) }
            return ClipboardCopyResult(copiedCount: 0, wroteImageRepresentation: false, wroteSVG: false, wrotePDF: false, message: msg)
        }

        let pbKey = ObjectIdentifier(pasteboard)
        retainedProviders.removeValue(forKey: pbKey)
        pasteboard.clearContents()

        var wroteImage = false
        var wroteSVG = false
        var wrotePDF = false

        if resolved.count == 1, let single = resolved.first {
            let pbItem = NSPasteboardItem()
            pbItem.setString(single.fileURL.absoluteString, forType: .fileURL)
            if !libraryKey.isEmpty {
                pbItem.setString(libraryKey, forType: sourceLibraryKeyType)
            }
            if !single.itemId.isEmpty {
                pbItem.setString(single.itemId, forType: itemIdType)
            }

            let ext = single.ext
            let isNonImageMedia = TroveFormat.videoExts.contains(ext)
                || TroveFormat.rawExts.contains(ext)
                || TroveFormat.audioExts.contains(ext)
                || TroveFormat.fontExts.contains(ext)

            if !isNonImageMedia {
                if ext == "svg" {
                    if single.fileSize > 0 && single.fileSize <= maxSVGBytes,
                       let svgData = try? Data(contentsOf: single.fileURL)
                    {
                        pbItem.setData(svgData, forType: svgType)
                        wroteSVG = true
                    }
                    let provider = LazyImagePasteboardProvider(
                        fileURL: single.fileURL,
                        fallbackThumbPath: single.thumbPath,
                        isSVG: true,
                        maxLongEdgePx: maxLazyLongEdgePx,
                        pasteboardKey: pbKey
                    )
                    retainedProviders[pbKey] = provider
                    pbItem.setDataProvider(provider, forTypes: [.png])
                    wroteImage = true
                } else if ext == "pdf" {
                    if single.fileSize > 0 && single.fileSize <= maxLazyImageBytes,
                       let pdfData = try? Data(contentsOf: single.fileURL)
                    {
                        pbItem.setData(pdfData, forType: .pdf)
                        wrotePDF = true
                    }
                } else if ext == "png" && single.fileSize > 0 && single.fileSize <= maxDirectPNGBytes {
                    if let pngData = try? Data(contentsOf: single.fileURL) {
                        pbItem.setData(pngData, forType: .png)
                        wroteImage = true
                    }
                } else if staticRasterCopyExts.contains(ext) && single.fileSize > 0 && single.fileSize <= maxLazyImageBytes {
                    let provider = LazyImagePasteboardProvider(
                        fileURL: single.fileURL,
                        fallbackThumbPath: single.thumbPath,
                        isSVG: false,
                        maxLongEdgePx: maxLazyLongEdgePx,
                        pasteboardKey: pbKey
                    )
                    retainedProviders[pbKey] = provider
                    pbItem.setDataProvider(provider, forTypes: [.png, .tiff])
                    wroteImage = true
                }
            }

            // Never write plain-text `.string` file path to avoid pasting file paths into Figma/Photoshop/Notes.
            pasteboard.writeObjects([pbItem])

            let msg: String
            if !datalessIds.isEmpty {
                msg = "已复制 1 项本地素材（已跳过 \(datalessIds.count) 项仅在 iCloud 云端的素材，正在后台按需下载）"
                if showToast { appState.showToast(msg, severity: .warning) }
                let idsToHydrate = datalessIds
                Task { @MainActor [weak appState] in
                    guard let appState else { return }
                    _ = await appState.hydrateItems(ids: idsToHydrate)
                }
            } else {
                msg = "已复制素材"
                if showToast { appState.showToast(msg) }
            }
            return ClipboardCopyResult(
                copiedCount: 1,
                wroteImageRepresentation: wroteImage,
                wroteSVG: wroteSVG,
                wrotePDF: wrotePDF,
                message: msg
            )
        } else {
            var pbItems: [NSPasteboardItem] = []
            pbItems.reserveCapacity(resolved.count)
            for item in resolved {
                let pbItem = NSPasteboardItem()
                pbItem.setString(item.fileURL.absoluteString, forType: .fileURL)
                if !libraryKey.isEmpty {
                    pbItem.setString(libraryKey, forType: sourceLibraryKeyType)
                }
                if !item.itemId.isEmpty {
                    pbItem.setString(item.itemId, forType: itemIdType)
                }
                pbItems.append(pbItem)
            }
            pasteboard.writeObjects(pbItems)

            let msg: String
            if !datalessIds.isEmpty {
                msg = "已复制 \(pbItems.count) 项本地素材（已跳过 \(datalessIds.count) 项仅在 iCloud 云端的素材，正在后台按需下载）"
                if showToast { appState.showToast(msg, severity: .warning) }
                let idsToHydrate = datalessIds
                Task { @MainActor [weak appState] in
                    guard let appState else { return }
                    _ = await appState.hydrateItems(ids: idsToHydrate)
                }
            } else {
                msg = "已复制 \(pbItems.count) 项素材"
                if showToast { appState.showToast(msg) }
            }
            return ClipboardCopyResult(
                copiedCount: pbItems.count,
                wroteImageRepresentation: false,
                wroteSVG: false,
                wrotePDF: false,
                message: msg
            )
        }
    }

    @MainActor
    fileprivate static func releaseProvider(for key: ObjectIdentifier, provider: LazyImagePasteboardProvider) {
        if retainedProviders[key] === provider {
            retainedProviders.removeValue(forKey: key)
        }
    }

    // MARK: - Paste into Library (⌘V / ⌥⇧⌘V)

    @MainActor
    static func triggerPaste(
        into appState: AppState,
        pasteboard: NSPasteboard = .general,
        targetFolderId: String? = nil,
        allowSelfDuplicate: Bool = false
    ) {
        guard !PrivacyVaultController.shared.isPrivacyShieldActive else { return }
        Task { @MainActor [weak appState] in
            guard let appState else { return }
            _ = await paste(
                into: appState,
                pasteboard: pasteboard,
                targetFolderId: targetFolderId,
                allowSelfDuplicate: allowSelfDuplicate,
                showToast: true
            )
        }
    }

    @MainActor
    @discardableResult
    static func paste(
        into appState: AppState,
        pasteboard: NSPasteboard = .general,
        targetFolderId: String? = nil,
        allowSelfDuplicate: Bool = false,
        showToast: Bool = true
    ) async -> ClipboardPasteResult {
        guard !PrivacyVaultController.shared.isPrivacyShieldActive else {
            return ClipboardPasteResult(handled: false, source: nil, importedCount: 0, skippedCount: 0, message: nil)
        }
        guard let lib = appState.libHandle else {
            let msg = "请先打开资源库再粘贴导入"
            if showToast { appState.showToast(msg) }
            return ClipboardPasteResult(handled: false, source: nil, importedCount: 0, skippedCount: 0, message: msg)
        }
        guard appState.guardWritableForLibraryMutation() else {
            return ClipboardPasteResult(handled: false, source: nil, importedCount: 0, skippedCount: 0, message: appState.readOnlyReasonMessage)
        }

        let resolvedFolderId: String? = {
            if let fid = targetFolderId, !fid.isEmpty { return fid }
            if case .folder(let fid) = appState.scope { return fid }
            return nil
        }()
        let libPath = appState.libraryPath
        let currentLibKey = libPath.isEmpty ? "" : TrovePaths.libraryKey(for: URL(fileURLWithPath: libPath))

        // Self-paste marker guard (must run before P1..P4 so copying an image from Trove
        // with both `.fileURL` and `public.png` does not fall through to P2 and self-duplicate).
        let pbItems = pasteboard.pasteboardItems ?? []
        let hasSelfLibraryTag: Bool = !currentLibKey.isEmpty && pbItems.contains { item in
            item.string(forType: sourceLibraryKeyType) == currentLibKey
        }
        let fileURLs = extractLocalFileURLs(from: pasteboard)
        let allFilesInsideCurrentLib: Bool = !fileURLs.isEmpty && fileURLs.allSatisfy {
            ImportPipelineController.isSameOrInsideLibrary($0, libraryPath: libPath)
        }

        if !allowSelfDuplicate && (hasSelfLibraryTag || allFilesInsideCurrentLib) {
            let msg = "剪贴板素材来自当前资源库（按 ⌥⇧⌘V 可强制复制一份）"
            if showToast { appState.showToast(msg) }
            return ClipboardPasteResult(
                handled: true,
                source: .localFiles,
                importedCount: 0,
                skippedCount: max(1, fileURLs.count),
                message: msg
            )
        }

        // === P1: Local File URLs ===
        if !fileURLs.isEmpty {
            let fm = FileManager.default
            let existing = fileURLs.filter { fm.fileExists(atPath: $0.path) }
            if !existing.isEmpty {
                if appState.libraryKind == .inPlaceFolder {
                    let summary = await appState.importExternalURLsIntoInPlace(
                        existing,
                        targetFolderId: resolvedFolderId,
                        preserveFolderStructure: true,
                        allowDuplicateFromInsideRoot: allowSelfDuplicate,
                        reason: "剪贴板粘贴",
                        showToastOnComplete: showToast
                    )
                    return ClipboardPasteResult(
                        handled: true,
                        source: .localFiles,
                        importedCount: summary.imported,
                        skippedCount: summary.skippedDuplicates + summary.skippedUnsupported,
                        message: ImportPipelineController.formatSummaryToast(summary),
                        importedIds: summary.importedIds
                    )
                }
                if allowSelfDuplicate {
                    let stageDir = TrovePaths.clipboardStagingDir()
                        .appendingPathComponent("dup-\(UUID().uuidString)", isDirectory: true)
                    try? fm.createDirectory(at: stageDir, withIntermediateDirectories: true)
                    defer { try? fm.removeItem(at: stageDir) }

                    var urlsToImport: [URL] = []
                    for (idx, u) in existing.enumerated() {
                        if ImportPipelineController.isSameOrInsideLibrary(u, libraryPath: libPath) {
                            let baseName = u.lastPathComponent
                            let dst = stageDir.appendingPathComponent(idx == 0 ? baseName : "\(idx)_\(baseName)")
                            if (try? fm.copyItem(at: u, to: dst)) != nil {
                                urlsToImport.append(dst)
                            }
                        } else {
                            urlsToImport.append(u)
                        }
                    }
                    let summary = await appState.importController.importURLs(
                        urlsToImport,
                        appState: appState,
                        targetFolderId: resolvedFolderId,
                        preserveFolderStructure: true,
                        skipDuplicates: false,
                        showToastOnComplete: showToast
                    )
                    return ClipboardPasteResult(
                        handled: true,
                        source: .localFiles,
                        importedCount: summary.imported,
                        skippedCount: summary.skippedDuplicates + summary.skippedUnsupported,
                        message: ImportPipelineController.formatSummaryToast(summary),
                        importedIds: summary.importedIds
                    )
                } else {
                    let summary = await appState.importController.importURLs(
                        existing,
                        appState: appState,
                        targetFolderId: resolvedFolderId,
                        preserveFolderStructure: true,
                        skipDuplicates: true,
                        showToastOnComplete: showToast
                    )
                    return ClipboardPasteResult(
                        handled: true,
                        source: .localFiles,
                        importedCount: summary.imported,
                        skippedCount: summary.skippedDuplicates + summary.skippedUnsupported,
                        message: ImportPipelineController.formatSummaryToast(summary),
                        importedIds: summary.importedIds
                    )
                }
            }
        }

        let sourceURL = extractSourceURL(from: pasteboard)

        // === P2: Bitmap Image Data (GIF / WebP / PNG / HEIC / JPEG / TIFF -> PNG preserving ICC) ===
        if let bitmap = await extractBitmapDataFromPasteboardAsync(pasteboard) {
            if appState.libraryKind == .inPlaceFolder {
                return await appState.writePastedDataIntoInPlace(
                    data: bitmap.data,
                    ext: bitmap.ext,
                    source: .bitmapImage,
                    targetFolderId: resolvedFolderId,
                    sourceURL: sourceURL,
                    showToast: showToast
                )
            }
            if let stagedImage = writeStagedClipboardData(bitmap.data, ext: bitmap.ext) {
                defer { try? FileManager.default.removeItem(at: stagedImage) }
                let summary = await appState.importController.importURLs(
                    [stagedImage],
                    appState: appState,
                    targetFolderId: resolvedFolderId,
                    preserveFolderStructure: false,
                    sourceURL: sourceURL,
                    skipDuplicates: false,
                    showToastOnComplete: showToast
                )
                return ClipboardPasteResult(
                    handled: true,
                    source: .bitmapImage,
                    importedCount: summary.imported,
                    skippedCount: summary.skippedDuplicates + summary.skippedUnsupported,
                    message: ImportPipelineController.formatSummaryToast(summary),
                    importedIds: summary.importedIds
                )
            }
        }

        // === P3: SVG (`public.svg-image` or plain-text `<svg...svg>` <= 10MB) & PDF ===
        if let svgData = extractSVGData(from: pasteboard) {
            if appState.libraryKind == .inPlaceFolder {
                return await appState.writePastedDataIntoInPlace(
                    data: svgData,
                    ext: "svg",
                    source: .svg,
                    targetFolderId: resolvedFolderId,
                    sourceURL: sourceURL,
                    showToast: showToast
                )
            }
            if let stagedSVG = writeStagedClipboardData(svgData, ext: "svg") {
                defer { try? FileManager.default.removeItem(at: stagedSVG) }
                let summary = await appState.importController.importURLs(
                    [stagedSVG],
                    appState: appState,
                    targetFolderId: resolvedFolderId,
                    preserveFolderStructure: false,
                    sourceURL: sourceURL,
                    skipDuplicates: false,
                    showToastOnComplete: showToast
                )
                return ClipboardPasteResult(
                    handled: true,
                    source: .svg,
                    importedCount: summary.imported,
                    skippedCount: summary.skippedDuplicates + summary.skippedUnsupported,
                    message: ImportPipelineController.formatSummaryToast(summary),
                    importedIds: summary.importedIds
                )
            }
        }

        if let pdfData = pasteboard.data(forType: .pdf), !pdfData.isEmpty {
            if appState.libraryKind == .inPlaceFolder {
                return await appState.writePastedDataIntoInPlace(
                    data: pdfData,
                    ext: "pdf",
                    source: .pdf,
                    targetFolderId: resolvedFolderId,
                    sourceURL: sourceURL,
                    showToast: showToast
                )
            }
            if let stagedPDF = writeStagedClipboardData(pdfData, ext: "pdf") {
                defer { try? FileManager.default.removeItem(at: stagedPDF) }
                let summary = await appState.importController.importURLs(
                    [stagedPDF],
                    appState: appState,
                    targetFolderId: resolvedFolderId,
                    preserveFolderStructure: false,
                    sourceURL: sourceURL,
                    skipDuplicates: false,
                    showToastOnComplete: showToast
                )
                return ClipboardPasteResult(
                    handled: true,
                    source: .pdf,
                    importedCount: summary.imported,
                    skippedCount: summary.skippedDuplicates + summary.skippedUnsupported,
                    message: ImportPipelineController.formatSummaryToast(summary),
                    importedIds: summary.importedIds
                )
            }
        }

        // === P4: HTTP(S) Media Direct Link via Rust `trove_ingest_collect_json` ===
        if let remoteURL = extractRemoteHTTPURL(from: pasteboard) {
            var inPlaceDest: String? = nil
            if appState.libraryKind == .inPlaceFolder {
                guard let resolvedDir = await appState.resolveInPlaceIngestDirectory(
                    targetFolderId: resolvedFolderId,
                    reason: "链接采集"
                ) else {
                    let msg = "已取消链接采集"
                    if showToast { appState.showToast(msg) }
                    return ClipboardPasteResult(handled: true, source: .remoteURL, importedCount: 0, skippedCount: 0, message: msg)
                }
                inPlaceDest = resolvedDir
            }
            if showToast {
                appState.showToast("正在从链接采集素材…")
            }
            let res = await appState.ingestManager.collectRemoteURL(
                remoteURL,
                targetFolderId: resolvedFolderId,
                inPlaceDestDir: inPlaceDest
            )
            let ok = (res?["status"] as? String) == "success"
            let data = res?["data"] as? [String: Any]
            let imported = (data?["imported"] as? NSNumber)?.intValue ?? 0
            let importedIds = (data?["ids"] as? [String]) ?? []
            let skippedArr = (data?["skipped"] as? [Any]) ?? []
            if ok && imported > 0 && appState.libHandle === lib {
                await appState.applyPostImportRefresh(lib: lib, importedIds: importedIds)
                if appState.libHandle === lib, !importedIds.isEmpty {
                    appState.applyEnabledAutoRules(trigger: .ingest, itemIds: importedIds)
                }
            }
            let msg: String
            if ok && imported > 0 {
                msg = "已从剪贴板链接采集 \(imported) 项素材"
            } else if ok && !skippedArr.isEmpty {
                msg = "链接素材已存在或已跳过"
            } else {
                msg = (res?["message"] as? String) ?? "链接采集失败"
            }
            if showToast { appState.showToast(msg) }
            return ClipboardPasteResult(
                handled: ok || res != nil,
                source: .remoteURL,
                importedCount: imported,
                skippedCount: skippedArr.count,
                message: msg,
                importedIds: importedIds
            )
        }

        // === P5: Plain Text / AI Prompt / Code Snippet / Color Swatch / CSS Gradient (Virtual Asset, In-Place Zero Disk Pollution) ===
        if let rawText = pasteboard.string(forType: .string) {
            let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty && trimmed.utf8.count <= maxPlainTextPasteBytes {
                if appState.libraryKind == .eagleLegacy {
                    let msg = TroveL10n.t(
                        "clipboard.paste.text_requires_v3",
                        fallback: "轻量文本、Prompt 与色卡粘贴仅支持 Trove (.trovelib) 或原位文件夹库"
                    )
                    if showToast { appState.showToast(msg, severity: .info) }
                    return ClipboardPasteResult(handled: false, source: nil, importedCount: 0, skippedCount: 0, message: msg)
                }

                let classified = classifyPlainTextPayload(trimmed)
                let virtualFolders: [String] = {
                    guard let fid = resolvedFolderId, !fid.isEmpty else { return [] }
                    let isReadOnlyPhysicalInPlace = (appState.libraryKind == .inPlaceFolder)
                        && (appState.flatFolders.first(where: { $0.id == fid })?.isPhysicalFS == true)
                    return isReadOnlyPhysicalInPlace ? [] : [fid]
                }()
                let jdir = appState.journalDir

                appState.libraryWatcher?.markSelfWrite()
                let res = await Task.detached(priority: .userInitiated) {
                    var bodyJson: [String: Any]? = nil
                    if let hexes = classified.paletteHexes {
                        bodyJson = ["colors": hexes]
                    } else if let css = classified.gradientCSS {
                        bodyJson = ["css": css]
                    } else if let lang = classified.codeLang {
                        bodyJson = ["lang": lang]
                    }
                    return lib.createVirtualAsset(
                        kind: classified.kind,
                        name: classified.name,
                        bodyText: classified.bodyText,
                        bodyJson: bodyJson,
                        tags: [],
                        folders: virtualFolders,
                        url: nil,
                        journalDir: jdir
                    )
                }.value
                guard appState.libHandle === lib else {
                    return ClipboardPasteResult(handled: true, source: nil, importedCount: 0, skippedCount: 0, message: nil)
                }
                appState.libraryWatcher?.markSelfWrite()

                let ok = FFIJSON.isSuccess(res)
                let createdId = ((res?["data"] as? [String: Any])?["id"] as? String)
                    ?? (res?["id"] as? String)
                if ok && appState.libHandle === lib {
                    let importedIds = createdId.map { [$0] } ?? []
                    await appState.applyPostImportRefresh(lib: lib, importedIds: importedIds)
                    let msg = TroveL10n.f(
                        "clipboard.paste.virtual_created_fmt",
                        fallback: "已保存剪贴板%@「%@」",
                        classified.kind.displayName,
                        classified.name
                    )
                    if showToast { appState.showToast(msg, severity: .success, undoable: true) }
                    return ClipboardPasteResult(
                        handled: true,
                        source: nil,
                        importedCount: 1,
                        skippedCount: 0,
                        message: msg,
                        importedIds: importedIds
                    )
                } else {
                    let errMsg = res.flatMap { FFIJSON.nonEmptyStr($0, "message") }
                        ?? TroveLibraryHandle.lastError()?.displayText
                        ?? TroveL10n.t("virtual.toast.create_failed", fallback: "创建轻量资产失败")
                    if showToast { appState.showToast(errMsg, severity: .error) }
                    return ClipboardPasteResult(
                        handled: false,
                        source: nil,
                        importedCount: 0,
                        skippedCount: 0,
                        message: errMsg
                    )
                }
            }
        }

        let emptyMsg = TroveL10n.t("clipboard.paste.empty", fallback: "剪贴板中没有可导入的图片、文件、链接或文本")
        if showToast { appState.showToast(emptyMsg) }
        return ClipboardPasteResult(handled: false, source: nil, importedCount: 0, skippedCount: 0, message: emptyMsg)
    }

    // MARK: - Plain-Text Clipboard Classification (Color Swatch / Gradient / AI Prompt / Code / Note)

    private struct ClassifiedPlainTextPayload: Sendable {
        let kind: VirtualPayloadKind
        let name: String
        let bodyText: String
        let paletteHexes: [String]?
        let gradientCSS: String?
        let codeLang: String?
    }

    private nonisolated static func normalizeHexColorToken(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("#") else { return nil }
        let hex = String(trimmed.dropFirst())
        guard hex.count == 3 || hex.count == 6 else { return nil }
        guard hex.unicodeScalars.allSatisfy({
            ($0.value >= 48 && $0.value <= 57)
                || ($0.value >= 65 && $0.value <= 70)
                || ($0.value >= 97 && $0.value <= 102)
        }) else { return nil }
        if hex.count == 3 {
            let expanded = hex.map { "\($0)\($0)" }.joined()
            return "#\(expanded.uppercased())"
        }
        return "#\(hex.uppercased())"
    }

    private nonisolated static func titleFromFirstLine(_ text: String, fallback: String) -> String {
        for rawLine in text.components(separatedBy: .newlines) {
            var line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.hasPrefix("```") { continue }
            while line.hasPrefix("#") {
                line = String(line.dropFirst()).trimmingCharacters(in: .whitespaces)
            }
            if !line.isEmpty {
                if line.count > 44 {
                    return String(line.prefix(44)) + "…"
                }
                return line
            }
        }
        return fallback
    }

    private nonisolated static func classifyPlainTextPayload(_ trimmed: String) -> ClassifiedPlainTextPayload {
        // 1) Pure HEX color / color palette (1..32 hex tokens)
        let separators = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",;|/"))
        let tokens = trimmed.components(separatedBy: separators).filter { !$0.isEmpty }
        if !tokens.isEmpty && tokens.count <= 32 {
            let normalized = tokens.compactMap { normalizeHexColorToken($0) }
            if normalized.count == tokens.count {
                let uniqueHexes = normalized.reduce(into: [String]()) { acc, h in
                    if !acc.contains(h) { acc.append(h) }
                }
                let name = uniqueHexes.count == 1
                    ? uniqueHexes[0]
                    : TroveL10n.f("clipboard.paste.palette_name_fmt", fallback: "色板 (%lld 色)", uniqueHexes.count)
                return ClassifiedPlainTextPayload(
                    kind: .palette,
                    name: name,
                    bodyText: uniqueHexes.joined(separator: " "),
                    paletteHexes: uniqueHexes,
                    gradientCSS: nil,
                    codeLang: nil
                )
            }
        }

        // 2) CSS Gradient expression
        let lower = trimmed.lowercased()
        if (lower.hasPrefix("linear-gradient(") || lower.hasPrefix("radial-gradient(") || lower.hasPrefix("conic-gradient("))
            && lower.contains(")")
            && trimmed.count <= 1024
        {
            return ClassifiedPlainTextPayload(
                kind: .gradient,
                name: TroveL10n.t("clipboard.paste.gradient_name", fallback: "CSS 渐变"),
                bodyText: trimmed,
                paletteHexes: nil,
                gradientCSS: trimmed,
                codeLang: nil
            )
        }

        // 3) AI Prompt Template (Midjourney / SD / ComfyUI / {{variable}} template)
        let hasTemplateVars = trimmed.contains("{{") && trimmed.contains("}}")
        let promptMarkers = [
            "--ar ", "--v ", "--style ", "--stylize", "--chaos ", "--no ", "--sref ", "--cref ",
            "negative prompt:", "(masterpiece", "best quality,", "ultra-detailed,", "photorealistic,",
        ]
        if hasTemplateVars || promptMarkers.contains(where: { lower.contains($0) }) {
            let name = titleFromFirstLine(
                trimmed,
                fallback: TroveL10n.t("clipboard.paste.prompt_name", fallback: "AI 提示词")
            )
            return ClassifiedPlainTextPayload(
                kind: .promptTemplate,
                name: name,
                bodyText: trimmed,
                paletteHexes: nil,
                gradientCSS: nil,
                codeLang: nil
            )
        }

        // 4) Code Snippet (fenced block or strong multi-line code structure)
        if trimmed.hasPrefix("```") {
            let lines = trimmed.components(separatedBy: .newlines)
            let fenceLang = lines.first.map {
                String($0.dropFirst(3)).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            }
            var bodyLines = Array(lines.dropFirst())
            if let last = bodyLines.last?.trimmingCharacters(in: .whitespaces), last == "```" {
                bodyLines.removeLast()
            }
            let unwrapped = bodyLines.joined(separator: "\n")
            let name = titleFromFirstLine(
                unwrapped,
                fallback: TroveL10n.t("clipboard.paste.code_name", fallback: "代码片段")
            )
            return ClassifiedPlainTextPayload(
                kind: .codeSnippet,
                name: name,
                bodyText: unwrapped.isEmpty ? trimmed : unwrapped,
                paletteHexes: nil,
                gradientCSS: nil,
                codeLang: (fenceLang?.isEmpty == false) ? fenceLang : nil
            )
        }

        let isMultiLine = trimmed.contains("\n")
        let codeLangHint: String? = {
            if trimmed.hasPrefix("#!/") { return "bash" }
            if (trimmed.hasPrefix("{") && trimmed.hasSuffix("}")) || (trimmed.hasPrefix("[") && trimmed.hasSuffix("]")) {
                if let d = trimmed.data(using: .utf8), (try? JSONSerialization.jsonObject(with: d)) != nil {
                    return "json"
                }
            }
            guard isMultiLine else { return nil }
            if trimmed.contains("func ") && (trimmed.contains("->") || trimmed.contains("struct ") || trimmed.contains("import SwiftUI") || trimmed.contains("import Foundation")) {
                return "swift"
            }
            if trimmed.contains("fn ") && (trimmed.contains("let mut ") || trimmed.contains("pub fn ") || trimmed.contains("impl ")) {
                return "rust"
            }
            if trimmed.contains("def ") && (trimmed.contains(":") && (trimmed.contains("return ") || trimmed.contains("import "))) {
                return "python"
            }
            if (trimmed.contains("const ") || trimmed.contains("function ") || trimmed.contains("export ")) && (trimmed.contains("=>") || trimmed.contains(";")) {
                return trimmed.contains(": string") || trimmed.contains("interface ") ? "typescript" : "javascript"
            }
            if lower.contains("select ") && lower.contains(" from ") {
                return "sql"
            }
            if trimmed.contains("{") && trimmed.contains("}") && trimmed.contains(";") {
                return "text"
            }
            return nil
        }()

        if let codeLangHint {
            let name = titleFromFirstLine(
                trimmed,
                fallback: TroveL10n.t("clipboard.paste.code_name", fallback: "代码片段")
            )
            return ClassifiedPlainTextPayload(
                kind: .codeSnippet,
                name: name,
                bodyText: trimmed,
                paletteHexes: nil,
                gradientCSS: nil,
                codeLang: codeLangHint == "text" ? nil : codeLangHint
            )
        }

        // 5) Fallback Plain Text / Copywriting Note
        let name = titleFromFirstLine(
            trimmed,
            fallback: TroveL10n.t("clipboard.paste.note_name", fallback: "剪贴板文本")
        )
        return ClassifiedPlainTextPayload(
            kind: .markdownNote,
            name: name,
            bodyText: trimmed,
            paletteHexes: nil,
            gradientCSS: nil,
            codeLang: nil
        )
    }

    // MARK: - TIFF -> PNG Lossless Conversion (Preserving ICC Profile)

    nonisolated static func convertTIFFDataToPNGPreservingICC(_ tiffData: Data) -> Data? {
        guard let src = CGImageSourceCreateWithData(
            tiffData as CFData,
            [kCGImageSourceShouldCache: false] as CFDictionary
        ),
        let cgImage = CGImageSourceCreateImageAtIndex(src, 0, nil)
        else { return nil }

        let srcProps = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        let outData = NSMutableData()
        guard let dst = CGImageDestinationCreateWithData(outData, UTType.png.identifier as CFString, 1, nil) else {
            return nil
        }

        var dstProps: [CFString: Any] = [:]
        if let srcProps {
            let preserveKeys: [CFString] = [
                kCGImagePropertyProfileName,
                kCGImagePropertyColorModel,
                kCGImagePropertyDPIWidth,
                kCGImagePropertyDPIHeight,
                kCGImagePropertyPixelWidth,
                kCGImagePropertyPixelHeight,
                kCGImagePropertyOrientation,
            ]
            for k in preserveKeys {
                if let val = srcProps[k] {
                    dstProps[k] = val
                }
            }
        }
        // CGImage preserves its embedded CGColorSpace (Display P3 / Adobe RGB / sRGB ICC);
        // ImageIO writes the iCCP chunk automatically into the PNG output.
        CGImageDestinationAddImage(dst, cgImage, dstProps.isEmpty ? nil : (dstProps as CFDictionary))
        guard CGImageDestinationFinalize(dst) else { return nil }
        return outData as Data
    }

    // MARK: - Pasteboard Extraction & Staging Helpers

    private static func extractLocalFileURLs(from pasteboard: NSPasteboard) -> [URL] {
        var out: [URL] = []
        var seen = Set<String>()

        // Prefer AppKit's object reader first so macOS Finder `file:///.file/id=...` file reference URLs
        // are resolved to real filesystem paths cleanly.
        if let objs = pasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL] {
            for rawURL in objs where rawURL.isFileURL {
                let resolved = ((rawURL as NSURL).filePathURL ?? rawURL).standardizedFileURL
                if seen.insert(resolved.path).inserted {
                    out.append(resolved)
                }
            }
        }

        if let items = pasteboard.pasteboardItems {
            for item in items {
                if let rawStr = item.string(forType: .fileURL),
                   let rawURL = URL(string: rawStr),
                   rawURL.isFileURL
                {
                    let resolved = ((rawURL as NSURL).filePathURL ?? rawURL).standardizedFileURL
                    if seen.insert(resolved.path).inserted {
                        out.append(resolved)
                    }
                }
            }
        }

        return out
    }

    @MainActor
    private static func extractBitmapDataFromPasteboardAsync(_ pasteboard: NSPasteboard) async -> (data: Data, ext: String)? {
        // Check `.gif` (and `.webp`) BEFORE `.png` so animated GIFs copied from browsers
        // (which also place a static first-frame PNG on NSPasteboard) stay animated.
        let directBitmapTypes: [(NSPasteboard.PasteboardType, String)] = [
            (gifType, "gif"),
            (webpType, "webp"),
            (.png, "png"),
            (heicType, "heic"),
            (jpegType, "jpg"),
        ]
        for (pbType, ext) in directBitmapTypes {
            if let data = pasteboard.data(forType: pbType), !data.isEmpty {
                return (data, ext)
            }
        }
        if let tiffData = pasteboard.data(forType: .tiff), !tiffData.isEmpty {
            // Offload large TIFF -> PNG ICC-preserving transcodes off @MainActor to prevent UI stalls.
            let pngData: Data?
            if tiffData.count >= 256 * 1024 {
                pngData = await Task.detached(priority: .userInitiated) {
                    Self.convertTIFFDataToPNGPreservingICC(tiffData)
                }.value
            } else {
                pngData = Self.convertTIFFDataToPNGPreservingICC(tiffData)
            }
            if let pngData, !pngData.isEmpty {
                return (pngData, "png")
            }
            return (tiffData, "tiff")
        }
        return nil
    }

    private static func extractSVGData(from pasteboard: NSPasteboard) -> Data? {
        if let raw = pasteboard.data(forType: svgType), !raw.isEmpty, raw.count <= maxSVGBytes {
            return raw
        }
        if let str = pasteboard.string(forType: .string) {
            return extractSVGFromPlainText(str)
        }
        return nil
    }

    nonisolated static func extractSVGFromPlainText(_ text: String) -> Data? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= maxSVGBytes else { return nil }
        let low = trimmed.lowercased()
        let startsLikeSVG = low.hasPrefix("<svg")
            || ((low.hasPrefix("<?xml") || low.hasPrefix("<!--")) && low.contains("<svg"))
        guard startsLikeSVG, low.contains("</svg>") else { return nil }
        return Data(trimmed.utf8)
    }

    private static func extractSourceURL(from pasteboard: NSPasteboard) -> String? {
        for pbType in [urlType, chromiumSourceURLType] {
            if let str = pasteboard.string(forType: pbType),
               let valid = extractValidRemoteHTTPURL(str)
            {
                return valid
            }
        }
        return nil
    }

    private static func extractRemoteHTTPURL(from pasteboard: NSPasteboard) -> String? {
        if let str = pasteboard.string(forType: urlType),
           let valid = extractValidRemoteHTTPURL(str)
        {
            return valid
        }
        if let str = pasteboard.string(forType: .string),
           let valid = extractValidRemoteHTTPURL(str)
        {
            return valid
        }
        return nil
    }

    nonisolated static func extractValidRemoteHTTPURL(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.count <= 4096,
              !trimmed.contains("\n"),
              !trimmed.contains("\r"),
              !trimmed.contains(" "),
              let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              let host = url.host,
              !host.isEmpty
        else { return nil }
        return trimmed
    }

    private static func writeStagedClipboardData(_ data: Data, ext: String) -> URL? {
        let dir = TrovePaths.clipboardStagingDir()
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd_HHmmss"
        let stamp = f.string(from: Date())
        let shortId = String(UUID().uuidString.prefix(6)).lowercased()
        let cleanExt = ext.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
        let url = dir.appendingPathComponent("Clipboard_\(stamp)_\(shortId).\(cleanExt)")
        do {
            try data.write(to: url, options: .atomic)
            return url
        } catch {
            fputs("[ClipboardService] stage write failed: \(error.localizedDescription)\n", stderr)
            return nil
        }
    }
}

// MARK: - Lazy Pasteboard Image Provider (Capped at 4096px Long Edge)

private final class LazyImagePasteboardProvider: NSObject, NSPasteboardItemDataProvider {
    private let fileURL: URL
    private let fallbackThumbPath: String?
    private let isSVG: Bool
    private let maxLongEdgePx: Int
    private let pasteboardKey: ObjectIdentifier

    init(
        fileURL: URL,
        fallbackThumbPath: String?,
        isSVG: Bool,
        maxLongEdgePx: Int,
        pasteboardKey: ObjectIdentifier
    ) {
        self.fileURL = fileURL
        self.fallbackThumbPath = fallbackThumbPath
        self.isSVG = isSVG
        self.maxLongEdgePx = maxLongEdgePx
        self.pasteboardKey = pasteboardKey
        super.init()
    }

    func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        let targetUTType: UTType
        if type == .png {
            targetUTType = .png
        } else if type == .tiff {
            targetUTType = .tiff
        } else {
            return
        }

        if let cgImage = decodeCappedCGImage() {
            if let encoded = encodeCGImage(cgImage, as: targetUTType) {
                item.setData(encoded, forType: type)
            }
        }
    }

    func pasteboardFinishedWithDataProvider(_ pasteboard: NSPasteboard) {
        let key = pasteboardKey
        Task { @MainActor [weak self] in
            guard let self else { return }
            ClipboardService.releaseProvider(for: key, provider: self)
        }
    }

    private func decodeCappedCGImage() -> CGImage? {
        if isSVG {
            // Prefer crisp vector rasterization of the original SVG over low-res fallback thumbnails.
            if let cg = rasterizeSVG(at: fileURL, maxLongEdge: maxLongEdgePx) {
                return cg
            }
            if let thumb = fallbackThumbPath,
               let cg = loadImageIOCapped(at: URL(fileURLWithPath: thumb), maxLongEdge: maxLongEdgePx)
            {
                return cg
            }
            return nil
        }
        return loadImageIOCapped(at: fileURL, maxLongEdge: maxLongEdgePx)
    }

    private func loadImageIOCapped(at url: URL, maxLongEdge: Int) -> CGImage? {
        let srcOpts: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let src = CGImageSourceCreateWithURL(url as CFURL, srcOpts as CFDictionary) else {
            return nil
        }
        var targetMaxPx = maxLongEdge
        if let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] {
            let w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
            let h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
            let nativeMax = max(w, h)
            if nativeMax > 0 && nativeMax < maxLongEdge {
                targetMaxPx = nativeMax
            }
        }
        let thumbOpts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, targetMaxPx),
        ]
        if let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, thumbOpts as CFDictionary) {
            return cg
        }
        return CGImageSourceCreateImageAtIndex(src, 0, srcOpts as CFDictionary)
    }

    private func rasterizeSVG(at url: URL, maxLongEdge: Int) -> CGImage? {
        guard let nsImage = NSImage(contentsOf: url) else { return nil }
        let rawSize = nsImage.size
        let srcW = rawSize.width > 0 ? rawSize.width : 1024
        let srcH = rawSize.height > 0 ? rawSize.height : 1024
        let srcMax = max(srcW, srcH)
        let cap = CGFloat(min(maxLongEdge, 2048))
        let targetLongEdge = min(cap, max(srcMax, 1024))
        let scale = targetLongEdge / srcMax
        let outW = max(1, Int((srcW * scale).rounded()))
        let outH = max(1, Int((srcH * scale).rounded()))
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: outW,
            height: outH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.interpolationQuality = .high

        let prev = NSGraphicsContext.current
        let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: false)
        NSGraphicsContext.current = nsCtx
        nsImage.draw(
            in: NSRect(x: 0, y: 0, width: outW, height: outH),
            from: .zero,
            operation: .sourceOver,
            fraction: 1.0
        )
        nsCtx.flushGraphics()
        NSGraphicsContext.current = prev
        return ctx.makeImage()
    }

    private func encodeCGImage(_ image: CGImage, as utType: UTType) -> Data? {
        let outData = NSMutableData()
        guard let dst = CGImageDestinationCreateWithData(outData, utType.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(dst, image, nil)
        guard CGImageDestinationFinalize(dst) else { return nil }
        return outData as Data
    }
}
