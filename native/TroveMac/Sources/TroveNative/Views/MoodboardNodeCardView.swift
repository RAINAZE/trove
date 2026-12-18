import SwiftUI

// MARK: - Reusable Moodboard Node Card (Shared with Floating PureRef Reference Panel)

struct MoodboardNodeCardView: View, Equatable {
    let boardId: String
    let node: MoodboardNode
    let resolutionScale: CGFloat
    let resolvedPaths: MoodboardResolvedImagePaths?
    let isWritable: Bool
    let readOnlyReason: String
    var allowLightboxButton: Bool = true
    var dragCoordinateSpaceName: String = MoodboardCoordinateSpace.floatingViewport
    let liveScaleProvider: () -> CGFloat
    let onBringToFront: () -> Void
    let onCommitPosition: (_ x: Double, _ y: Double) -> Void
    let onResizeCommit: (_ width: Double, _ height: Double) -> Void
    let onSaveNote: (_ note: String) -> Void
    let onRemove: () -> Void
    let onOpenLightbox: () -> Void
    let onJumpBackToBook: () -> Void
    let onShowReadOnlyToast: () -> Void

    @ViewState private var dragDelta: CGSize = .zero
    @ViewState private var resizeDelta: CGSize = .zero
    @ViewState private var hovered: Bool = false
    @ViewState private var showNoteEditor: Bool = false
    @ViewState private var noteDraft: String = ""

    static func == (lhs: MoodboardNodeCardView, rhs: MoodboardNodeCardView) -> Bool {
        lhs.boardId == rhs.boardId
            && lhs.node == rhs.node
            && lhs.resolutionScale == rhs.resolutionScale
            && lhs.resolvedPaths == rhs.resolvedPaths
            && lhs.isWritable == rhs.isWritable
            && lhs.readOnlyReason == rhs.readOnlyReason
            && lhs.allowLightboxButton == rhs.allowLightboxButton
            && lhs.dragCoordinateSpaceName == rhs.dragCoordinateSpaceName
    }

    private var adaptiveMaxPixel: Int {
        let displayPx = max(node.w, node.h) * Double(resolutionScale) * 2.0
        if displayPx >= 1100 { return 1600 }
        if displayPx >= 640 { return 1024 }
        return 512
    }

    private var thumbPath: String? {
        guard node.kind == .image || node.kind == .pageExcerpt else { return nil }
        return resolvedPaths?.preferredPath(forMaxPixel: adaptiveMaxPixel)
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
        let trimmedNote = node.note.trimmingCharacters(in: .whitespacesAndNewlines)

        ZStack(alignment: .topTrailing) {
            cardContent(trimmedNote: trimmedNote)
                .frame(width: liveWidth, height: liveHeight)
                .overlay { BoardAnnotationPins(annotations: node.annotations) }
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(
                            hovered ? Color.white.opacity(0.68) : Color.white.opacity(0.18),
                            lineWidth: hovered ? 1.2 : 0.7
                        )
                )
                .shadow(color: .black.opacity(node.kind == .frame ? 0.06 : 0.24), radius: node.kind == .frame ? 2 : 10, y: 4)

            if hovered {
                HStack(spacing: 4) {
                    if allowLightboxButton && (node.kind == .image || node.kind == .pageExcerpt) {
                        let nodeActionLabel = node.kind == .pageExcerpt
                            ? TroveL10n.t("moodboard.s2.node.jump_book", fallback: "回跳原书页码")
                            : TroveL10n.t("moodboard.s2.node.view_large", fallback: "查看大图")
                        Button {
                            if node.kind == .pageExcerpt {
                                onJumpBackToBook()
                            } else {
                                onOpenLightbox()
                            }
                        } label: {
                            Image(systemName: node.kind == .pageExcerpt ? "book.pages" : "arrow.up.left.and.arrow.down.right")
                                .font(.system(size: 10, weight: .semibold))
                                .frame(width: 24, height: 24)
                                .background(.black.opacity(0.68), in: Circle())
                                .foregroundStyle(node.kind == .pageExcerpt ? .orange : .white)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .help(nodeActionLabel)
                        .accessibilityLabel(nodeActionLabel)
                    }

                    Button {
                        guard isWritable else {
                            onShowReadOnlyToast()
                            return
                        }
                        noteDraft = node.note
                        showNoteEditor = true
                    } label: {
                        Image(systemName: trimmedNote.isEmpty ? "text.bubble" : "text.bubble.fill")
                            .font(.system(size: 10, weight: .semibold))
                            .frame(width: 24, height: 24)
                            .background(.black.opacity(0.68), in: Circle())
                            .foregroundStyle(trimmedNote.isEmpty ? .white : Color.accentColor)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!isWritable || node.locked)
                    .help(isWritable ? TroveL10n.t("moodboard.s2.card.edit_note", fallback: "编辑备注") : readOnlyReason)
                    .accessibilityLabel(TroveL10n.t("moodboard.s2.card.edit_note", fallback: "编辑备注"))

                    Button {
                        guard isWritable else {
                            onShowReadOnlyToast()
                            return
                        }
                        onRemove()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .semibold))
                            .frame(width: 24, height: 24)
                            .background(.black.opacity(0.68), in: Circle())
                            .foregroundStyle(.white)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!isWritable || node.locked)
                    .help(isWritable ? TroveL10n.t("moodboard.s2.node.remove", fallback: "从画板移除") : readOnlyReason)
                    .accessibilityLabel(TroveL10n.t("moodboard.s2.node.remove", fallback: "从画板移除"))
                }
                .padding(6)
            }

            if hovered && !node.locked && isWritable, let grip = gripSize {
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
                            .help(TroveL10n.t("moodboard.s2.card.resize_help", fallback: "拖拽缩放卡片"))
                    }
                }
                .frame(width: liveWidth, height: liveHeight)
            }
        }
        .rotationEffect(.degrees(node.rotation))
        .offset(x: node.x + dragDelta.width, y: node.y + dragDelta.height)
        .onHover { hovered = $0 }
        .simultaneousGesture(
            TapGesture().onEnded {
                guard isWritable else { return }
                onBringToFront()
            }
        )
        .gesture(
            DragGesture(minimumDistance: 2, coordinateSpace: .named(dragCoordinateSpaceName))
                .onChanged { val in
                    guard isWritable, node.canMove else { return }
                    dragDelta = MoodboardDragGeometry.canvasDelta(
                        fromViewportTranslation: val.translation,
                        canvasScale: liveScaleProvider()
                    )
                }
                .onEnded { val in
                    guard isWritable, node.canMove else { return }
                    let delta = MoodboardDragGeometry.canvasDelta(
                        fromViewportTranslation: val.translation,
                        canvasScale: liveScaleProvider()
                    )
                    let newX = node.x + Double(delta.width)
                    let newY = node.y + Double(delta.height)
                    dragDelta = .zero
                    onCommitPosition(newX, newY)
                }
        )
        .popover(isPresented: $showNoteEditor) {
            VStack(alignment: .leading, spacing: 10) {
                Text(TroveL10n.t("moodboard.s2.card.note_title", fallback: "卡片备注"))
                    .font(.headline)
                TextField(TroveL10n.t("moodboard.s2.card.note_ph", fallback: "输入灯光、构图或色彩说明…"), text: $noteDraft)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 240)
                HStack {
                    Spacer()
                    Button(TroveL10n.t("moodboard.s2.btn.cancel", fallback: "取消")) { showNoteEditor = false }
                    Button(TroveL10n.t("moodboard.s2.btn.save", fallback: "保存")) {
                        guard isWritable else {
                            onShowReadOnlyToast()
                            showNoteEditor = false
                            return
                        }
                        onSaveNote(noteDraft)
                        showNoteEditor = false
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!isWritable)
                }
            }
            .padding(14)
        }
    }

    @ViewBuilder
    private func cardContent(trimmedNote: String) -> some View {
        switch node.kind {
        case .image:
            ZStack(alignment: .bottomLeading) {
                AsyncItemThumbnailView(
                    itemId: node.itemId,
                    path: thumbPath,
                    maxPixel: adaptiveMaxPixel,
                    placeholderIcon: "photo"
                )
                .frame(width: liveWidth, height: liveHeight)

                if !trimmedNote.isEmpty {
                    Text(trimmedNote)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .padding(8)
                }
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
                Text(trimmedNote.isEmpty ? TroveL10n.t("moodboard.s2.note.empty_placeholder", fallback: "空便签") : trimmedNote)
                    .font(.callout)
                    .foregroundStyle(.black.opacity(0.82))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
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
                        .foregroundStyle(.white.opacity(0.92))
                        .lineLimit(1)
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(tint.opacity(0.22))
                Spacer()
            }
            .background(tint.opacity(0.10))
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
                        .foregroundStyle(.white.opacity(0.7))
                    Text(node.title.isEmpty ? TroveL10n.t("moodboard.s2.swatch.board_title", fallback: "画板主色卡") : node.title)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                    Spacer()
                }
                HStack(spacing: 4) {
                    ForEach(hexes, id: \.self) { hex in
                        VStack(spacing: 3) {
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(MoodboardCanvasView.colorFromHex(hex))
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                            Text(hex)
                                .font(.system(size: 9, design: .monospaced))
                                .foregroundStyle(.white.opacity(0.75))
                                .lineLimit(1)
                        }
                    }
                }
            }
            .padding(10)
            .background(Color.black.opacity(0.55))

        case .pageExcerpt:
            ZStack(alignment: .bottomLeading) {
                AsyncItemThumbnailView(
                    itemId: node.id,
                    path: node.excerptImagePath ?? thumbPath,
                    maxPixel: adaptiveMaxPixel,
                    placeholderIcon: "book.pages"
                )
                HStack(spacing: 4) {
                    Image(systemName: "book.pages.fill")
                        .font(.system(size: 9))
                        .foregroundStyle(.orange)
                    Text(node.title.isEmpty ? TroveL10n.t("moodboard.s2.excerpt.default_title", fallback: "画册摘页") : node.title)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 3.5)
                .background(Color.black.opacity(0.72), in: Capsule())
                .padding(6)
            }
        }
    }
}
