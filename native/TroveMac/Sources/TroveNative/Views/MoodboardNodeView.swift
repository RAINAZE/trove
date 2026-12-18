import AppKit
import SwiftUI

// MARK: - Moodboard Pre-Sorted & Pre-Resolved Path Cache Helpers

struct MoodboardResolvedImagePaths: Equatable {
    let safeOriginalPath: String?
    let safeThumbPath: String?

    func preferredPath(forMaxPixel maxPixel: Int) -> String? {
        if maxPixel >= 1024 {
            return safeOriginalPath ?? safeThumbPath
        }
        return safeThumbPath ?? safeOriginalPath
    }
}

enum MoodboardNodeCacheBuilder {
    static func sortedNodes(for board: MoodboardDoc) -> [MoodboardNode] {
        board.items.sorted { $0.zIndex < $1.zIndex }
    }

    @MainActor
    static func sortedVisibleNodes(for board: MoodboardDoc, appState: AppState) -> [MoodboardNode] {
        board.items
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
    }

    @MainActor
    static func canvasNodes(for board: MoodboardDoc, appState: AppState) -> [MoodboardNode] {
        BoardSections.projected(sortedVisibleNodes(for: board, appState: appState))
    }

    @MainActor
    static func resolveImagePaths(
        for nodes: [MoodboardNode],
        appState: AppState,
        reusing existing: [String: MoodboardResolvedImagePaths] = [:]
    ) -> [String: MoodboardResolvedImagePaths] {
        guard let lib = appState.libHandle else { return [:] }
        var out: [String: MoodboardResolvedImagePaths] = [:]
        out.reserveCapacity(nodes.count)
        for node in nodes {
            guard node.kind == .image || node.kind == .pageExcerpt else { continue }
            guard !node.itemId.isEmpty, out[node.itemId] == nil else { continue }
            if appState.isItemHiddenInLockedVault(itemId: node.itemId) {
                continue
            }
            if let cached = existing[node.itemId] {
                out[node.itemId] = cached
                continue
            }
            guard let idx = appState.itemIndex(forItemId: node.itemId) else { continue }
            let op = lib.originalPath(itemIdx: idx)
            let tp = lib.thumbPath(itemIdx: idx)
            let safeOp = (op != nil && !op!.isEmpty && !ICloudPlatformService.isDataless(path: op)) ? op : nil
            let safeTp = (tp != nil && !tp!.isEmpty && !ICloudPlatformService.isDataless(path: tp)) ? tp : nil
            out[node.itemId] = MoodboardResolvedImagePaths(safeOriginalPath: safeOp, safeThumbPath: safeTp)
        }
        return out
    }
}

// MARK: - Moodboard Node View (Image / Note / Frame / Swatch + HD Zoom + Resize + Rotate)

struct MoodboardNodeView: View, Equatable {
    let boardId: String
    let node: MoodboardNode
    let resolutionScale: CGFloat
    let resolvedPaths: MoodboardResolvedImagePaths?
    let isSelected: Bool
    let singleSelection: Bool
    let isWritable: Bool
    let readOnlyReason: String
    let externalDragDelta: CGSize
    let dragCoordinateSpaceName: String
    let liveScaleProvider: () -> CGFloat
    let onSelect: (_ toggleMulti: Bool) -> Void
    let onEditText: () -> Void
    let onOpenLightbox: () -> Void
    let onDoubleClickImage: () -> Void
    let onJumpBackToBook: () -> Void
    let onCopySwatchHex: (_ hex: String) -> Void
    let onDragChanged: (_ rawDx: Double, _ rawDy: Double) -> Void
    let onDragEnded: (_ rawDx: Double, _ rawDy: Double) -> Void
    let onResizeCommit: (_ newW: Double, _ newH: Double) -> Void
    let onNodeAction: (MoodboardCanvasView.NodeAction) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.appearsActive) private var appearsActive

    @ViewState private var hovered: Bool = false
    @ViewState private var resizeDelta: CGSize = .zero

    static func == (lhs: MoodboardNodeView, rhs: MoodboardNodeView) -> Bool {
        lhs.boardId == rhs.boardId
            && lhs.node == rhs.node
            && lhs.resolutionScale == rhs.resolutionScale
            && lhs.resolvedPaths == rhs.resolvedPaths
            && lhs.isSelected == rhs.isSelected
            && lhs.singleSelection == rhs.singleSelection
            && lhs.isWritable == rhs.isWritable
            && lhs.readOnlyReason == rhs.readOnlyReason
            && lhs.externalDragDelta == rhs.externalDragDelta
            && lhs.dragCoordinateSpaceName == rhs.dragCoordinateSpaceName
    }

    /// Dynamically upgrades requested resolution as canvas settles at higher zoom or card enlarges.
    private var adaptiveMaxPixel: Int {
        let displayPx = max(node.w, node.h) * Double(resolutionScale) * 2.0
        if displayPx >= 1100 { return 1600 }
        if displayPx >= 640 { return 1024 }
        return 512
    }

    private var imagePath: String? {
        guard node.kind == .image || node.kind == .pageExcerpt else { return nil }
        return resolvedPaths?.preferredPath(forMaxPixel: adaptiveMaxPixel)
    }

    private var selectionKeylineColor: Color {
        let isHighContrast = colorSchemeContrast == .increased
        if !appearsActive {
            return colorScheme == .dark ? Color.white.opacity(0.38) : Color.black.opacity(0.38)
        }
        if isHighContrast {
            return colorScheme == .dark ? Color.white : Color.black
        }
        return colorScheme == .dark ? Color.white.opacity(0.92) : Color.black.opacity(0.84)
    }

    private var selectionKeylineWidth: CGFloat {
        colorSchemeContrast == .increased ? 2.0 : 1.5
    }

    private func resolvedSize(for delta: CGSize) -> CGSize {
        MoodboardLayout.size(width: node.w, height: node.h, delta: delta, aspectLocked: node.aspectLocked)
    }

    private var gripSize: CGFloat? {
        let scale = max(0.05, liveScaleProvider())
        let frame = CGRect(x: 0, y: 0, width: liveWidth * scale, height: liveHeight * scale)
        return MoodboardLayout.grip(in: frame).map { $0.width / scale }
    }

    private var liveWidth: CGFloat {
        resolvedSize(for: resizeDelta).width
    }

    private var liveHeight: CGFloat {
        resolvedSize(for: resizeDelta).height
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            nodeContent
                .frame(width: liveWidth, height: liveHeight)
                .overlay { BoardAnnotationPins(annotations: node.annotations) }
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(
                            hovered && !isSelected
                                ? (colorScheme == .dark ? Color.white.opacity(0.36) : Color.black.opacity(0.28))
                                : Color.primary.opacity(0.14),
                            lineWidth: hovered && !isSelected ? 1.0 : 0.75
                        )
                )
                .overlay {
                    if isSelected {
                        let lw = selectionKeylineWidth
                        let gap: CGFloat = 2.0
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(selectionKeylineColor, lineWidth: lw)
                            .padding(-(gap + lw))
                            .allowsHitTesting(false)
                    }
                }
                .shadow(color: .black.opacity(node.kind == .frame ? 0.04 : 0.18), radius: node.kind == .frame ? 2 : 10, y: 4)

            // Top-right hover controls
            if (hovered || isSelected) && gripSize != nil {
                HStack(spacing: 4) {
                    if node.locked || node.positionLocked {
                        Image(systemName: node.locked ? "lock.fill" : "pin.fill")
                            .font(.system(size: 9.5, weight: .semibold))
                            .frame(width: 22, height: 22)
                            .background(.orange.opacity(0.85), in: Circle())
                            .foregroundStyle(.white)
                    }

                    if node.kind == .image {
                        Button {
                            onOpenLightbox()
                        } label: {
                            Image(systemName: "arrow.up.left.and.arrow.down.right")
                                .font(.system(size: 10, weight: .semibold))
                                .frame(width: 24, height: 24)
                                .background(.black.opacity(0.68), in: Circle())
                                .foregroundStyle(.white)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .help(TroveL10n.t("moodboard.s2.node.view_large", fallback: "查看大图"))
                        .accessibilityLabel(TroveL10n.t("moodboard.s2.node.view_large", fallback: "查看大图"))
                    } else if node.kind == .note || node.kind == .frame {
                        Button {
                            onEditText()
                        } label: {
                            Image(systemName: "pencil")
                                .font(.system(size: 10, weight: .semibold))
                                .frame(width: 24, height: 24)
                                .background(.black.opacity(0.68), in: Circle())
                                .foregroundStyle(.white)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .help(TroveL10n.t("moodboard.s2.node.edit_content", fallback: "编辑内容"))
                        .accessibilityLabel(TroveL10n.t("moodboard.s2.node.edit_content", fallback: "编辑内容"))
                    }

                    Button {
                        onNodeAction(.remove)
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .semibold))
                            .frame(width: 24, height: 24)
                            .background(.black.opacity(0.68), in: Circle())
                            .foregroundStyle(.white)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .help(TroveL10n.t("moodboard.s2.node.remove", fallback: "从画板移除"))
                    .accessibilityLabel(TroveL10n.t("moodboard.s2.node.remove", fallback: "从画板移除"))
                }
                .padding(6)
            }

            // Suppress the grip on small cards so that a drag always moves them.
            if isSelected && singleSelection && !node.locked && isWritable, let grip = gripSize {
                VStack {
                    Spacer()
                    HStack {
                        Spacer()
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.system(size: grip * 0.4, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: grip * 0.7, height: grip * 0.7)
                            .background(Color.accentColor, in: RoundedRectangle(cornerRadius: grip * 0.16, style: .continuous))
                            .frame(width: grip, height: grip)
                            .contentShape(Rectangle())
                            .accessibilityLabel(TroveL10n.t("delivery.board.resize", fallback: "调整卡片尺寸"))
                            .highPriorityGesture(
                                DragGesture(minimumDistance: 1, coordinateSpace: .named(dragCoordinateSpaceName))
                                    .onChanged { val in
                                        resizeDelta = MoodboardDragGeometry.localResizeDelta(
                                            fromViewportTranslation: val.translation,
                                            canvasScale: liveScaleProvider(),
                                            nodeRotationDegrees: node.rotation
                                        )
                                    }
                                    .onEnded { val in
                                        let finalDelta = MoodboardDragGeometry.localResizeDelta(
                                            fromViewportTranslation: val.translation,
                                            canvasScale: liveScaleProvider(),
                                            nodeRotationDegrees: node.rotation
                                        )
                                        let finalSize = resolvedSize(for: finalDelta)
                                        resizeDelta = .zero
                                        onResizeCommit(Double(finalSize.width), Double(finalSize.height))
                                    }
                            )
                            .help(
                                node.aspectLocked
                                    ? TroveL10n.t("moodboard.s2.node.resize_aspect_help", fallback: "拖拽等比缩放")
                                    : TroveL10n.t("moodboard.s2.node.resize_free_help", fallback: "拖拽自由缩放")
                            )
                    }
                }
                .frame(width: liveWidth, height: liveHeight)
            }
        }
        .rotationEffect(.degrees(node.rotation))
        .offset(x: node.x + externalDragDelta.width, y: node.y + externalDragDelta.height)
        .onHover { hovered = $0 }
        .onTapGesture(count: 2) {
            if node.kind == .image {
                onDoubleClickImage()
            } else if node.kind == .note || node.kind == .frame {
                onEditText()
            }
        }
        .simultaneousGesture(
            TapGesture().onEnded {
                let multi = NSEvent.modifierFlags.contains(.command) || NSEvent.modifierFlags.contains(.shift)
                onSelect(multi)
            }
        )
        .gesture(
            DragGesture(minimumDistance: 2, coordinateSpace: .named(dragCoordinateSpaceName))
                .onChanged { val in
                    let delta = MoodboardDragGeometry.canvasDelta(
                        fromViewportTranslation: val.translation,
                        canvasScale: liveScaleProvider()
                    )
                    onDragChanged(Double(delta.width), Double(delta.height))
                }
                .onEnded { val in
                    let delta = MoodboardDragGeometry.canvasDelta(
                        fromViewportTranslation: val.translation,
                        canvasScale: liveScaleProvider()
                    )
                    onDragEnded(Double(delta.width), Double(delta.height))
                }
        )
        .contextMenu {
            if node.kind == .pageExcerpt, !node.itemId.isEmpty {
                Button(TroveL10n.t("moodboard.s2.node.jump_book", fallback: "回跳原书页码")) {
                    onJumpBackToBook()
                }
                Divider()
            } else if node.kind == .image, !node.itemId.isEmpty {
                Button(TroveL10n.t("moodboard.s2.ctx.open_lightbox", fallback: "在灯箱中查看")) { onOpenLightbox() }
                Divider()
            } else if node.kind == .note || node.kind == .frame {
                Button(TroveL10n.t("moodboard.s2.ctx.edit_text", fallback: "编辑标题与正文…")) { onEditText() }
                Divider()
            }
            Button(
                node.aspectLocked
                    ? TroveL10n.t("moodboard.s2.ctx.disable_aspect_lock", fallback: "关闭等比锁定")
                    : TroveL10n.t("moodboard.s2.ctx.enable_aspect_lock", fallback: "开启等比锁定")
            ) { onNodeAction(.toggleAspectLock) }
            Button(
                node.locked
                    ? TroveL10n.t("moodboard.s2.hud.unlock_node", fallback: "解锁节点")
                    : TroveL10n.t("delivery.board.lock", fallback: "完全锁定")
            ) { onNodeAction(.toggleLock) }
            Button(node.positionLocked ? TroveL10n.t("delivery.board.unlockPos", fallback: "解锁位置") : TroveL10n.t("delivery.board.position", fallback: "锁定位置")) { onNodeAction(.togglePositionLock) }
                .disabled(node.locked || !isWritable)
            Divider()
            Button(TroveL10n.t("moodboard.s2.action.rotate_left", fallback: "左旋 15°")) { onNodeAction(.rotate(-15)) }
            Button(TroveL10n.t("moodboard.s2.action.rotate_right", fallback: "右旋 15°")) { onNodeAction(.rotate(15)) }
            if abs(node.rotation) > 0.1 {
                Button(TroveL10n.t("moodboard.s2.ctx.reset_angle", fallback: "重置角度 (0°)")) { onNodeAction(.resetRotation) }
            }
            Divider()
            Button(TroveL10n.t("moodboard.s2.action.bring_front", fallback: "置于顶层")) { onNodeAction(.bringToFront) }
            Button(TroveL10n.t("moodboard.s2.action.send_back", fallback: "置于底层")) { onNodeAction(.sendToBack) }
            Divider()
            Button(TroveL10n.t("moodboard.s2.node.remove", fallback: "从画板移除"), role: .destructive) { onNodeAction(.remove) }
        }
    }

    @ViewBuilder
    private var nodeContent: some View {
        switch node.kind {
        case .image:
            AsyncItemThumbnailView(
                itemId: node.itemId,
                path: imagePath,
                maxPixel: adaptiveMaxPixel,
                placeholderIcon: "photo"
            )

        case .pageExcerpt:
            ZStack(alignment: .bottomLeading) {
                AsyncItemThumbnailView(
                    itemId: node.id,
                    path: node.excerptImagePath ?? imagePath,
                    maxPixel: adaptiveMaxPixel,
                    placeholderIcon: "book.pages"
                )
                HStack(spacing: 5) {
                    Image(systemName: "book.pages.fill")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.orange)
                    Text(node.title.isEmpty ? TroveL10n.t("moodboard.s2.excerpt.default_title", fallback: "画册摘页") : node.title)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Color.black.opacity(0.72), in: Capsule())
                .padding(7)
            }

        case .note:
            let bg = MoodboardCanvasView.colorFromHex(node.colorHex.isEmpty ? "#FEF08A" : node.colorHex)
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 4) {
                    Image(systemName: "note.text")
                        .font(.caption2)
                        .foregroundStyle(.black.opacity(0.6))
                    Text(node.title.isEmpty ? TroveL10n.t("moodboard.s2.note.default_title", fallback: "便签") : node.title)
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.black.opacity(0.85))
                        .lineLimit(1)
                }
                Text(node.note.isEmpty ? TroveL10n.t("moodboard.s2.note.empty_prompt", fallback: "双击编辑内容…") : node.note)
                    .font(.callout)
                    .foregroundStyle(.black.opacity(0.82))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .multilineTextAlignment(.leading)
            }
            .padding(12)
            .background(bg)

        case .frame:
            let tint = MoodboardCanvasView.colorFromHex(node.colorHex.isEmpty ? "#BAE6FD" : node.colorHex)
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 6) {
                    Image(systemName: "rectangle.dashed")
                        .font(.caption2)
                        .foregroundStyle(tint)
                    Text(node.title.isEmpty ? TroveL10n.t("moodboard.s2.frame.default_title", fallback: "分组区域") : node.title)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(tint.opacity(0.18))
                Spacer()
            }
            .background(tint.opacity(0.08))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(tint.opacity(0.6), style: StrokeStyle(lineWidth: 1.4, dash: [6, 4]))
            )

        case .swatch:
            let hexes = node.colorHex
                .split(separator: ",")
                .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Image(systemName: "paintpalette.fill")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text(node.title.isEmpty ? TroveL10n.t("moodboard.s2.swatch.board_title", fallback: "画板主色卡") : node.title)
                        .font(.caption.weight(.semibold))
                    Spacer()
                    Text(TroveL10n.f("moodboard.s2.swatch.color_count", fallback: "%lld 色", hexes.count))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
                HStack(spacing: 4) {
                    ForEach(hexes, id: \.self) { hex in
                        Button {
                            onCopySwatchHex(hex)
                        } label: {
                            VStack(spacing: 3) {
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(MoodboardCanvasView.colorFromHex(hex))
                                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                                            .strokeBorder(.primary.opacity(0.12), lineWidth: 0.5)
                                    )
                                Text(hex)
                                    .font(.system(size: 9, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        .buttonStyle(.plain)
                        .help(TroveL10n.f("moodboard.s2.swatch.copy_help", fallback: "点按复制 %@", hex))
                    }
                }
            }
            .padding(10)
            .background(Color(nsColor: .controlBackgroundColor))
        }
    }
}
