import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// MARK: - Phase 4 Book Page Excerpt -> Moodboard Persistence Service (STATE_DIR Zero Pollution)

enum MoodboardPageExcerptService {
    /// Renders a Display P3 PNG excerpt of a book page into `<STATE_DIR>/moodboard_excerpts/<libKey>/`,
    /// appends a `.pageExcerpt` node to the target moodboard, and records `asset_links(book_excerpt)`.
    @MainActor
    @discardableResult
    static func addPageExcerpt(
        cgImage: CGImage,
        bookItemId: String,
        bookTitle: String,
        pageNumber: Int,
        boardId: String? = nil,
        appState: AppState
    ) -> MoodboardNode? {
        guard appState.isWritable else {
            appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
            return nil
        }
        let libKey = appState.libraryPath.isEmpty
            ? "default"
            : TrovePaths.libraryKey(for: URL(fileURLWithPath: appState.libraryPath))
        let outDir = TrovePaths.stateRoot()
            .appendingPathComponent("moodboard_excerpts", isDirectory: true)
            .appendingPathComponent(libKey, isDirectory: true)
        try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        let nodeId = "ex_\(UUID().uuidString.prefix(10))"
        let pngURL = outDir.appendingPathComponent("\(nodeId).png")

        // Ensure Display P3 PNG serialization
        guard writeDisplayP3PNG(cgImage: cgImage, to: pngURL) else {
            return nil
        }

        let targetBoardId = boardId ?? appState.activeMoodboardId
        var board = targetBoardId.flatMap { bid in appState.extendedMeta.doc.moodboards.first { $0.id == bid } }
            ?? appState.extendedMeta.doc.moodboards.first
            ?? MoodboardDoc(id: "mb_\(UUID().uuidString.prefix(8))", name: TroveL10n.t("moodboard.s2.default_name", fallback: "默认情绪板"), items: [])

        let col = board.items.count
        let aspect = max(0.45, min(2.2, Double(cgImage.width) / Double(max(1, cgImage.height))))
        let w = 260.0
        let h = max(140.0, min(420.0, w / aspect))
        let maxZ = (board.items.map(\.zIndex).max() ?? 0) + 1
        let cleanTitle = bookTitle.isEmpty ? TroveL10n.t("moodboard.s2.excerpt.default_title", fallback: "画册摘页") : bookTitle
        let node = MoodboardNode(
            id: nodeId,
            itemId: bookItemId,
            x: Double(col % 4) * 280.0 + 48.0,
            y: Double(col / 4) * 320.0 + 48.0,
            w: w,
            h: h,
            zIndex: maxZ,
            note: "P.\(pageNumber)",
            kind: .pageExcerpt,
            title: "\(cleanTitle) · P.\(pageNumber)",
            excerptImagePath: pngURL.path,
            sourcePageNumber: pageNumber
        )
        board.items.append(node)
        _ = appState.extendedMeta.upsertMoodboard(board)
        appState.activeMoodboardId = board.id

        // Record bidirectional `asset_links(book_excerpt)` in SQLite when writable
        if appState.isWritable, !bookItemId.isEmpty, let lib = appState.libHandle {
            let jDir = appState.journalDir
            let dstId = "moodboard:\(board.id):\(nodeId)"
            let meta: [String: Any] = [
                "page": pageNumber,
                "boardId": board.id,
                "nodeId": nodeId,
                "excerptPath": pngURL.path,
            ]
            Task.detached(priority: .utility) {
                _ = lib.runAction(
                    name: "asset.link",
                    params: [
                        "src_id": bookItemId,
                        "dst_id": dstId,
                        "link_kind": "book_excerpt",
                        "meta_json": meta,
                    ],
                    dryRun: false,
                    journalDir: jDir
                )
            }
        }
        return node
    }

    static func writeDisplayP3PNG(cgImage: CGImage, to url: URL) -> Bool {
        let w = cgImage.width
        let h = cgImage.height
        guard w > 0, h > 0 else { return false }
        let p3 = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let p3Image: CGImage
        if let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: p3, bitmapInfo: bitmapInfo) {
            ctx.interpolationQuality = .high
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
            p3Image = ctx.makeImage() ?? cgImage
        } else {
            p3Image = cgImage
        }
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            return false
        }
        CGImageDestinationAddImage(dest, p3Image, nil)
        return CGImageDestinationFinalize(dest)
    }

    @MainActor
    static func jumpBackToBook(node: MoodboardNode, appState: AppState) {
        guard !node.itemId.isEmpty, let idx = appState.itemIndex(forItemId: node.itemId) else { return }
        appState.openLightbox(itemIdx: idx)
        if let page = node.sourcePageNumber, page >= 1 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                NotificationCenter.default.post(
                    name: .troveJumpToBookPage,
                    object: nil,
                    userInfo: ["itemId": node.itemId, "page": page]
                )
            }
        }
    }
}
