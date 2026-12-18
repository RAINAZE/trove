import AppKit
import ImageIO
import UniformTypeIdentifiers

// MARK: - Display P3 Moodboard PNG & PDF Export

enum MoodboardCanvasExporter {
    struct RenderNodeInput: Sendable {
        let id: String
        let requiresImage: Bool
        let kind: MoodboardNodeKind
        let x: Double
        let y: Double
        let w: Double
        let h: Double
        let zIndex: Int
        let rotation: Double
        let title: String
        let note: String
        let colorHex: String
        let imagePath: String?
    }

    struct RenderConnectorInput: Sendable {
        let fromX: Double
        let fromY: Double
        let toX: Double
        let toY: Double
        let colorHex: String
    }

    /// Collects resolved disk image paths & connector endpoints on `@MainActor` so heavy decode & PNG/PDF rasterization
    /// can execute completely off-MainActor inside `Task.detached`.
    @MainActor
    static func collectRenderInputs(
        board: MoodboardDoc,
        appState: AppState,
        connectors: [MoodboardConnector] = []
    ) -> (nodes: [RenderNodeInput], connectors: [RenderConnectorInput], isDark: Bool) {
        let dark = (NSApp?.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) ?? .aqua) == .darkAqua
        let resolveSafeMediaPath: (UInt32) -> String? = { idx in
            guard appState.libHandle?.itemBrief(itemIdx: idx)?.isDeleted != true else { return nil }
            if let op = appState.libHandle?.originalPath(itemIdx: idx), !op.isEmpty, !ICloudPlatformService.isDataless(path: op), (ApplePhotosURI.isApplePhotosPath(op) || DeliveryManifest.readable(op)) {
                return op
            }
            if let tp = appState.libHandle?.thumbPath(itemIdx: idx), !tp.isEmpty, !ICloudPlatformService.isDataless(path: tp), DeliveryManifest.readable(tp) {
                return tp
            }
            return nil
        }
        let sorted = board.items
            .filter { node in
                if (node.kind == .image || node.kind == .pageExcerpt),
                   !node.itemId.isEmpty,
                   appState.isItemHiddenInLockedVault(itemId: node.itemId)
                {
                    return false
                }
                return true
            }
            .sorted { $0.zIndex < $1.zIndex }
        let nodesById = Dictionary(sorted.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let inputs: [RenderNodeInput] = sorted.map { node in
            let path: String? = {
                if node.kind == .pageExcerpt {
                    guard appState.itemIndex(forItemId: node.itemId) != nil, let ep = node.excerptImagePath,
                          DeliveryManifest.readable(ep), !ICloudPlatformService.isDataless(path: ep) else { return nil }
                    return ep
                }
                guard node.kind == .image, let idx = appState.itemIndex(forItemId: node.itemId) else { return nil }
                return resolveSafeMediaPath(idx)
            }()
            return RenderNodeInput(
                id: node.id,
                requiresImage: node.kind == .pageExcerpt || (node.kind == .image && !node.itemId.isEmpty),
                kind: node.kind,
                x: node.x,
                y: node.y,
                w: max(40.0, node.w),
                h: max(40.0, node.h),
                zIndex: node.zIndex,
                rotation: node.rotation,
                title: node.title,
                note: node.note,
                colorHex: node.colorHex,
                imagePath: path
            )
        }
        let connInputs: [RenderConnectorInput] = connectors.compactMap { c in
            guard let a = nodesById[c.fromNodeId], let b = nodesById[c.toNodeId] else { return nil }
            return RenderConnectorInput(
                fromX: a.x + max(40.0, a.w) * 0.5,
                fromY: a.y + max(40.0, a.h) * 0.5,
                toX: b.x + max(40.0, b.w) * 0.5,
                toY: b.y + max(40.0, b.h) * 0.5,
                colorHex: c.colorHex
            )
        }
        return (inputs, connInputs, dark)
    }

    /// Collects resolved disk image paths on `@MainActor` and renders a crisp high-DPI Display P3 PNG
    /// supporting all Moodboard 2.0 node types (images with rotation/notes, sticky notes, frames, swatches, connectors).
    @MainActor
    static func renderPNGData(
        board: MoodboardDoc,
        appState: AppState,
        scale: CGFloat = 2.0,
        padding: CGFloat = 48.0,
        isDark: Bool? = nil,
        connectors: [MoodboardConnector] = []
    ) -> Data? {
        guard !board.items.isEmpty else { return nil }
        let collected = collectRenderInputs(board: board, appState: appState, connectors: connectors)
        guard collected.nodes.count == board.items.count else { return nil }
        return renderPNGDataSync(
            nodes: collected.nodes,
            connectors: collected.connectors,
            scale: scale,
            padding: padding,
            isDark: isDark ?? collected.isDark
        )
    }

    @MainActor
    @discardableResult
    static func exportPNG(
        board: MoodboardDoc,
        appState: AppState,
        to url: URL,
        scale: CGFloat = 2.0,
        padding: CGFloat = 48.0,
        isDark: Bool? = nil
    ) -> Bool {
        guard !ImportPipelineController.isSameOrInsideLibrary(url, libraryPath: appState.libraryPath),
              let data = renderPNGData(
            board: board,
            appState: appState,
            scale: scale,
            padding: padding,
            isDark: isDark
        ) else {
            return false
        }
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            fputs("[MoodboardCanvasExporter] write PNG failed: \(error.localizedDescription)\n", stderr)
            return false
        }
    }

    nonisolated static func missingImageIDs(in nodes: [RenderNodeInput]) -> Set<String> {
        var checked: [String: Bool] = [:]
        var missing = Set<String>()
        for node in nodes where node.requiresImage {
            guard let path = node.imagePath else { missing.insert(node.id); continue }
            if checked[path] == nil {
                checked[path] = !ICloudPlatformService.isDataless(path: path)
                    && MediaImageDecoder.loadCGImage(atPath: path, maxPixelSize: 96) != nil
            }
            if checked[path] == false { missing.insert(node.id) }
        }
        return missing
    }

    nonisolated static func renderPNGDataSync(
        nodes: [RenderNodeInput],
        connectors: [RenderConnectorInput] = [],
        scale: CGFloat = 2.0,
        padding: CGFloat = 48.0,
        isDark: Bool = true,
        allowedBlanks: Set<String> = []
    ) -> Data? {
        guard !nodes.isEmpty else { return nil }

        let minX = nodes.map(\.x).min() ?? 0
        let minY = nodes.map(\.y).min() ?? 0
        let maxX = nodes.map { $0.x + $0.w }.max() ?? 400
        let maxY = nodes.map { $0.y + $0.h }.max() ?? 400

        let logicalW = max(160.0, (maxX - minX) + Double(padding) * 2.0)
        let logicalH = max(160.0, (maxY - minY) + Double(padding) * 2.0)

        let maxOutputPx = 8192.0
        let maxLogical = max(logicalW, logicalH)
        let effectiveScale = min(Double(max(1.0, scale)), maxOutputPx / max(1.0, maxLogical))
        let pxW = max(64, Int((logicalW * effectiveScale).rounded()))
        let pxH = max(64, Int((logicalH * effectiveScale).rounded()))

        let colorSpace = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(
            rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        )
        guard let ctx = CGContext(
            data: nil,
            width: pxW,
            height: pxH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo.rawValue
        ) else { return nil }

        ctx.interpolationQuality = .high
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)

        // Flip to top-left logical coordinate space matching SwiftUI canvas.
        ctx.translateBy(x: 0, y: CGFloat(pxH))
        ctx.scaleBy(x: CGFloat(effectiveScale), y: -CGFloat(effectiveScale))

        let complete = drawBoardScene(
            ctx: ctx,
            nodes: nodes,
            connectors: connectors,
            minX: minX,
            minY: minY,
            logicalW: logicalW,
            logicalH: logicalH,
            effectiveScale: effectiveScale,
            padding: padding,
            isDark: isDark,
            colorSpace: colorSpace,
            allowedBlanks: allowedBlanks
        )

        guard complete, let rendered = ctx.makeImage() else { return nil }
        let mutable = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(mutable, UTType.png.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(dest, rendered, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return mutable as Data
    }

    nonisolated static func renderPDFDataSync(
        nodes: [RenderNodeInput],
        connectors: [RenderConnectorInput] = [],
        padding: CGFloat = 48.0,
        isDark: Bool = false,
        allowedBlanks: Set<String> = []
    ) -> Data? {
        guard !nodes.isEmpty else { return nil }
        let minX = nodes.map(\.x).min() ?? 0
        let minY = nodes.map(\.y).min() ?? 0
        let maxX = nodes.map { $0.x + $0.w }.max() ?? 400
        let maxY = nodes.map { $0.y + $0.h }.max() ?? 400

        let logicalW = max(240.0, (maxX - minX) + Double(padding) * 2.0)
        let logicalH = max(240.0, (maxY - minY) + Double(padding) * 2.0)
        var mediaBox = CGRect(x: 0, y: 0, width: logicalW, height: logicalH)

        let pdfData = NSMutableData()
        guard let consumer = CGDataConsumer(data: pdfData as CFMutableData),
              let ctx = CGContext(consumer: consumer, mediaBox: &mediaBox, nil)
        else { return nil }

        let colorSpace = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
        ctx.beginPDFPage(nil)
        ctx.saveGState()
        ctx.translateBy(x: 0, y: CGFloat(logicalH))
        ctx.scaleBy(x: 1.0, y: -1.0)
        let complete = drawBoardScene(
            ctx: ctx,
            nodes: nodes,
            connectors: connectors,
            minX: minX,
            minY: minY,
            logicalW: logicalW,
            logicalH: logicalH,
            effectiveScale: 2.0,
            padding: padding,
            isDark: isDark,
            colorSpace: colorSpace,
            allowedBlanks: allowedBlanks
        )
        ctx.restoreGState()
        ctx.endPDFPage()
        ctx.closePDF()
        return complete ? pdfData as Data : nil
    }

    private nonisolated static func drawBoardScene(
        ctx: CGContext,
        nodes: [RenderNodeInput],
        connectors: [RenderConnectorInput],
        minX: Double,
        minY: Double,
        logicalW: Double,
        logicalH: Double,
        effectiveScale: Double,
        padding: CGFloat,
        isDark: Bool,
        colorSpace: CGColorSpace,
        allowedBlanks: Set<String>
    ) -> Bool {
        // Background fill
        let bgVal: CGFloat = isDark ? (22.0 / 255.0) : (244.0 / 255.0)
        ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [bgVal, bgVal, bgVal, 1.0])!)
        ctx.fill(CGRect(x: 0, y: 0, width: logicalW, height: logicalH))

        let cornerRadius: CGFloat = 10.0

        func cgColor(hex: String, fallback: [CGFloat], alpha: CGFloat = 1.0) -> CGColor {
            var clean = hex.trimmingCharacters(in: .whitespacesAndNewlines)
            if clean.hasPrefix("#") { clean.removeFirst() }
            guard clean.count == 6, let val = UInt64(clean, radix: 16) else {
                return CGColor(colorSpace: colorSpace, components: [fallback[0], fallback[1], fallback[2], alpha])!
            }
            let r = CGFloat((val >> 16) & 0xFF) / 255.0
            let g = CGFloat((val >> 8) & 0xFF) / 255.0
            let b = CGFloat(val & 0xFF) / 255.0
            return CGColor(colorSpace: colorSpace, components: [r, g, b, alpha])!
        }

        func drawText(_ text: String, in rect: CGRect, font: NSFont, color: NSColor) {
            guard !text.isEmpty else { return }
            let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: true)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = nsCtx
            let para = NSMutableParagraphStyle()
            para.lineBreakMode = .byTruncatingTail
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: color,
                .paragraphStyle: para,
            ]
            (text as NSString).draw(in: rect, withAttributes: attrs)
            NSGraphicsContext.restoreGraphicsState()
        }

        for node in nodes {
            let drawX = CGFloat(node.x - minX) + padding
            let drawY = CGFloat(node.y - minY) + padding
            let cardRect = CGRect(x: drawX, y: drawY, width: CGFloat(node.w), height: CGFloat(node.h))
            let cardPath = CGPath(
                roundedRect: cardRect,
                cornerWidth: cornerRadius,
                cornerHeight: cornerRadius,
                transform: nil
            )

            ctx.saveGState()
            if abs(node.rotation) > 0.01 {
                ctx.translateBy(x: cardRect.midX, y: cardRect.midY)
                ctx.rotate(by: CGFloat(node.rotation * .pi / 180.0))
                ctx.translateBy(x: -cardRect.midX, y: -cardRect.midY)
            }

            switch node.kind {
            case .image, .pageExcerpt:
                ctx.saveGState()
                ctx.setShadow(
                    offset: CGSize(width: 0, height: -4),
                    blur: 14,
                    color: CGColor(colorSpace: colorSpace, components: [0, 0, 0, 0.24])
                )
                let fillGray: CGFloat = isDark ? 0.16 : 0.90
                ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [fillGray, fillGray, fillGray, 1.0])!)
                ctx.addPath(cardPath)
                ctx.fillPath()
                ctx.restoreGState()

                ctx.saveGState()
                ctx.addPath(cardPath)
                ctx.clip()

                let decodeMaxPx = max(256, min(2048, Int(max(node.w, node.h) * effectiveScale * 1.2)))
                if let path = node.imagePath,
                   !ICloudPlatformService.isDataless(path: path),
                   let cg = MediaImageDecoder.loadCGImage(atPath: path, maxPixelSize: decodeMaxPx)
                {
                    let imgW = CGFloat(max(1, cg.width))
                    let imgH = CGFloat(max(1, cg.height))
                    let imgAspect = imgW / imgH
                    let rectAspect = cardRect.width / max(1.0, cardRect.height)
                    var destRect = cardRect
                    if imgAspect > rectAspect {
                        let scaledW = cardRect.height * imgAspect
                        destRect = CGRect(
                            x: cardRect.midX - scaledW * 0.5,
                            y: cardRect.minY,
                            width: scaledW,
                            height: cardRect.height
                        )
                    } else {
                        let scaledH = cardRect.width / max(0.01, imgAspect)
                        destRect = CGRect(
                            x: cardRect.minX,
                            y: cardRect.midY - scaledH * 0.5,
                            width: cardRect.width,
                            height: scaledH
                        )
                    }
                    ctx.saveGState()
                    ctx.translateBy(x: 0, y: destRect.minY + destRect.maxY)
                    ctx.scaleBy(x: 1, y: -1)
                    ctx.draw(cg, in: destRect)
                    ctx.restoreGState()
                }

                else if node.requiresImage && !allowedBlanks.contains(node.id) {
                    ctx.restoreGState()
                    ctx.restoreGState()
                    return false
                }

                let trimmedNote = node.note.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmedNote.isEmpty {
                    let inset: CGFloat = 8
                    let pillH: CGFloat = 24
                    let pillRect = CGRect(
                        x: cardRect.minX + inset,
                        y: cardRect.maxY - pillH - inset,
                        width: max(40, cardRect.width - inset * 2),
                        height: pillH
                    )
                    let pillPath = CGPath(roundedRect: pillRect, cornerWidth: 7, cornerHeight: 7, transform: nil)
                    ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.06, 0.06, 0.07, 0.78])!)
                    ctx.addPath(pillPath)
                    ctx.fillPath()
                    drawText(trimmedNote, in: pillRect.insetBy(dx: 7, dy: 4), font: .systemFont(ofSize: 11, weight: .medium), color: .white)
                }
                ctx.restoreGState()

                ctx.saveGState()
                let strokeAlpha: CGFloat = isDark ? 0.18 : 0.14
                let strokeVal: CGFloat = isDark ? 1.0 : 0.0
                ctx.setStrokeColor(CGColor(colorSpace: colorSpace, components: [strokeVal, strokeVal, strokeVal, strokeAlpha])!)
                ctx.setLineWidth(1.0)
                ctx.addPath(cardPath)
                ctx.strokePath()
                ctx.restoreGState()

            case .frame:
                let hex = node.colorHex.isEmpty ? "#BAE6FD" : node.colorHex
                ctx.setFillColor(cgColor(hex: hex, fallback: [0.73, 0.90, 0.99], alpha: 0.16))
                ctx.addPath(cardPath)
                ctx.fillPath()
                ctx.saveGState()
                ctx.setStrokeColor(cgColor(hex: hex, fallback: [0.73, 0.90, 0.99], alpha: 0.65))
                ctx.setLineWidth(1.5)
                ctx.setLineDash(phase: 0, lengths: [6, 4])
                ctx.addPath(cardPath)
                ctx.strokePath()
                ctx.restoreGState()
                drawText(
                    node.title.isEmpty ? TroveL10n.t("moodboard.s2.frame.default_title", fallback: "分组区域") : node.title,
                    in: cardRect.insetBy(dx: 12, dy: 10),
                    font: .systemFont(ofSize: 13, weight: .semibold),
                    color: isDark ? .white : .black
                )

            case .note:
                let hex = node.colorHex.isEmpty ? "#FEF08A" : node.colorHex
                ctx.saveGState()
                ctx.setShadow(
                    offset: CGSize(width: 0, height: -4),
                    blur: 10,
                    color: CGColor(colorSpace: colorSpace, components: [0, 0, 0, 0.20])
                )
                ctx.setFillColor(cgColor(hex: hex, fallback: [0.99, 0.94, 0.54], alpha: 1.0))
                ctx.addPath(cardPath)
                ctx.fillPath()
                ctx.restoreGState()
                drawText(
                    node.title.isEmpty ? TroveL10n.t("moodboard.s2.note.default_title", fallback: "便签") : node.title,
                    in: CGRect(x: cardRect.minX + 12, y: cardRect.minY + 10, width: max(20, cardRect.width - 24), height: 22),
                    font: .systemFont(ofSize: 13, weight: .semibold),
                    color: .black
                )
                drawText(
                    node.note,
                    in: CGRect(x: cardRect.minX + 12, y: cardRect.minY + 34, width: max(20, cardRect.width - 24), height: max(20, cardRect.height - 44)),
                    font: .systemFont(ofSize: 12),
                    color: NSColor.black.withAlphaComponent(0.82)
                )

            case .swatch:
                let cardBg: CGFloat = isDark ? 0.16 : 0.97
                ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [cardBg, cardBg, cardBg, 1.0])!)
                ctx.addPath(cardPath)
                ctx.fillPath()
                let hexes = node.colorHex
                    .split(separator: ",")
                    .map { String($0).trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }
                let cols = max(1, hexes.count)
                let swW = (cardRect.width - 20) / CGFloat(cols)
                for (k, hex) in hexes.enumerated() {
                    let sr = CGRect(
                        x: cardRect.minX + 10 + CGFloat(k) * swW,
                        y: cardRect.minY + 28,
                        width: max(8, swW - 4),
                        height: max(20, cardRect.height - 42)
                    )
                    ctx.setFillColor(cgColor(hex: hex, fallback: [0.5, 0.5, 0.5], alpha: 1.0))
                    ctx.fill(sr)
                }
                drawText(
                    node.title.isEmpty ? TroveL10n.t("moodboard.s2.swatch.short_title", fallback: "主色卡") : node.title,
                    in: CGRect(x: cardRect.minX + 10, y: cardRect.minY + 6, width: max(20, cardRect.width - 20), height: 18),
                    font: .systemFont(ofSize: 11, weight: .semibold),
                    color: isDark ? .white : .black
                )
            }

            ctx.restoreGState()
        }

        // Draw curved cubic Bezier connectors with arrowheads on top
        for conn in connectors {
            let p0 = CGPoint(x: CGFloat(conn.fromX - minX) + padding, y: CGFloat(conn.fromY - minY) + padding)
            let p1 = CGPoint(x: CGFloat(conn.toX - minX) + padding, y: CGFloat(conn.toY - minY) + padding)
            let dx = p1.x - p0.x
            let dy = p1.y - p0.y
            let ctrlOffset = max(40.0, min(180.0, hypot(dx, dy) * 0.32))
            let cp1 = CGPoint(x: p0.x + (dx >= 0 ? ctrlOffset : -ctrlOffset), y: p0.y)
            let cp2 = CGPoint(x: p1.x - (dx >= 0 ? ctrlOffset : -ctrlOffset), y: p1.y)

            let strokeCol = cgColor(hex: conn.colorHex, fallback: [0.22, 0.74, 0.97], alpha: 0.88)
            ctx.saveGState()
            ctx.setStrokeColor(strokeCol)
            ctx.setLineWidth(2.2)
            ctx.setLineCap(.round)
            ctx.move(to: p0)
            ctx.addCurve(to: p1, control1: cp1, control2: cp2)
            ctx.strokePath()

            // Arrowhead at p1 oriented along (p1 - cp2)
            let angle = atan2(p1.y - cp2.y, p1.x - cp2.x)
            let headLen: CGFloat = 10.0
            let spread: CGFloat = 0.45
            let a1 = CGPoint(x: p1.x - headLen * cos(angle - spread), y: p1.y - headLen * sin(angle - spread))
            let a2 = CGPoint(x: p1.x - headLen * cos(angle + spread), y: p1.y - headLen * sin(angle + spread))
            ctx.setFillColor(strokeCol)
            ctx.move(to: p1)
            ctx.addLine(to: a1)
            ctx.addLine(to: a2)
            ctx.closePath()
            ctx.fillPath()
            ctx.restoreGState()
        }
        return true
    }
}
