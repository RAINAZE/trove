import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers

extension Notification.Name {
    /// Posted when clicking a `.pageExcerpt` moodboard node to jump back to the exact source book & page.
    static let troveJumpToBookPage = Notification.Name("com.trove.jumpToBookPage")
    /// Posted by `FloatingMoodboardWindow` right before mutating a board so `MoodboardCanvasView` captures an Undo snapshot.
    static let troveMoodboardWillMutateFromFloating = Notification.Name("com.trove.moodboardWillMutateFromFloating")
    /// Routed from main Edit -> Undo / Redo menu while Moodboard scope is active so menu clicks never leak to SQLite Undo.
    static let troveMoodboardUndoRequested = Notification.Name("com.trove.moodboardUndoRequested")
    static let troveMoodboardRedoRequested = Notification.Name("com.trove.moodboardRedoRequested")
}

// MARK: - Moodboard 2.0 Canvas View

enum MoodboardCoordinateSpace {
    static let viewport = "trove.moodboard.viewport"
    static let floatingViewport = "trove.floatingMoodboard.viewport"
}

enum MoodboardDragGeometry {
    static let minScale: Double = 0.25

    /// Converts a pointer translation measured in the unscaled viewport coordinate space
    /// into canvas-space displacement (pre-`scaleEffect`).
    static func canvasDelta(fromViewportTranslation translation: CGSize, canvasScale: CGFloat) -> CGSize {
        let s = max(minScale, Double(canvasScale))
        return CGSize(
            width: Double(translation.width) / s,
            height: Double(translation.height) / s
        )
    }

    /// Converts a resize handle translation measured in the unscaled viewport coordinate space
    /// into the node's local width/height delta, accounting for both canvas zoom and node rotation.
    static func localResizeDelta(
        fromViewportTranslation translation: CGSize,
        canvasScale: CGFloat,
        nodeRotationDegrees: Double
    ) -> CGSize {
        let canvas = canvasDelta(fromViewportTranslation: translation, canvasScale: canvasScale)
        guard abs(nodeRotationDegrees) > 0.001 else { return canvas }
        let rad = -nodeRotationDegrees * .pi / 180.0
        let c = cos(rad)
        let sn = sin(rad)
        return CGSize(
            width: Double(canvas.width) * c - Double(canvas.height) * sn,
            height: Double(canvas.width) * sn + Double(canvas.height) * c
        )
    }
}

private final class MoodboardHostWindowRef {
    weak var window: NSWindow?
}

private final class MoodboardScrollMonitorBox {
    var token: Any?
    func detach() {
        if let token {
            NSEvent.removeMonitor(token)
            self.token = nil
        }
    }
    deinit {
        detach()
    }
}

private struct MoodboardWindowAccessor: NSViewRepresentable {
    let ref: MoodboardHostWindowRef

    func makeNSView(context: Context) -> TroveSafeWindowObserverView {
        let v = TroveSafeWindowObserverView(frame: .zero)
        v.onWindowChanged = { [weak ref] win in
            ref?.window = win
        }
        return v
    }

    func updateNSView(_ nsView: TroveSafeWindowObserverView, context: Context) {
        nsView.onWindowChanged = { [weak ref] win in
            ref?.window = win
        }
        let liveWin = nsView.liveWindow
        if ref.window !== liveWin {
            ref.window = liveWin
        }
    }

    static func dismantleNSView(_ nsView: TroveSafeWindowObserverView, coordinator: ()) {
        nsView.teardownObserver()
    }
}

/// Isolated leaf view for the Atlas zoom percentage button so 15 Hz live readout updates
/// NEVER invalidate or rebuild the `MoodboardCanvasView` body.
private struct AtlasZoomPercentButton: View {
    @ObservedObject var store: AtlasZoomReadoutStore
    var compact: Bool = false
    let onReset: () -> Void

    var body: some View {
        Button(action: onReset) {
            Text("\(store.zoomPercent)%")
                .font(.caption.monospacedDigit())
                .lineLimit(1)
                .fixedSize()
                .frame(minWidth: compact ? 34 : 40, minHeight: 24)
        }
        .buttonStyle(.plain)
        .help(TroveL10n.t("moodboard.s2.zoom.reset_help", fallback: "重置视图 (100%)"))
        .accessibilityLabel(TroveL10n.f("moodboard.s2.zoom.reset_a11y", fallback: "重置画布缩放，当前 %lld%%", store.zoomPercent))
    }
}

struct MoodboardCanvasView: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var searchDSL: SearchDSLStore
    @ObservedObject private var toastHud: ToastHudStore
    @ObservedObject private var connectorStore = MoodboardConnectorStore.shared
    @ObservedObject private var atlasStore = AtlasCanvasStore.shared

    init(appState: AppState) {
        self.appState = appState
        self._searchDSL = ObservedObject(wrappedValue: appState.searchDSL)
        self._toastHud = ObservedObject(wrappedValue: appState.toastHud)
    }
    @ObservedObject private var privacyVault = PrivacyVaultController.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ViewState private var hasAmbientAudioDock: Bool = AmbientAudioEngine.shared.currentAssetId != nil

    @ViewState private var canvasOffset: CGSize = .zero
    @ViewState private var dragStartOffset: CGSize = .zero
    @ViewState private var canvasScale: CGFloat = 1.0
    @ViewState private var settledCanvasScale: CGFloat = 1.0
    @ViewState private var scaleBase: CGFloat = 1.0
    @ViewState private var pinchStartOffset: CGSize? = nil
    @ViewState var viewportSize: CGSize = CGSize(width: 900, height: 640)

    // Pre-sorted node list & pre-resolved image paths (avoids sort + FFI + lstat on every pan/zoom frame)
    private struct BoardCacheKey: Equatable {
        let boardId: String
        let itemCount: Int
        let metaRevision: UInt64
        let libraryPath: String?
        let layoutRevision: UInt64
        let libRev: UInt64
        let vaultStateRevision: UInt64
    }
    @ViewState private var cachedSortedNodes: [MoodboardNode] = []
    @ViewState private var cachedImagePaths: [String: MoodboardResolvedImagePaths] = [:]
    @ViewState private var cachedPathsLibKey: String = ""
    @ViewState private var cachedBoardKey: BoardCacheKey? = nil
    @ViewState var colorArrangeTask: Task<Void, Never>? = nil
    @ViewState var semanticWorkbenchTask: Task<Void, Never>? = nil
    @ViewState var isSemanticWorkbenchBusy: Bool = false
    @ViewState private var isExportingBoard: Bool = false
    @ViewState private var linkReview: MoodboardLinkReview?
    @ViewState private var showReferences = false
    @ViewState var startSemanticPreview = false
    @ViewState var backfill: BoardBackfill?
    @ViewState private var showPrecision = false

    // Board management prompts
    @ViewState private var newBoardName: String = ""
    @ViewState private var showNewBoardPrompt: Bool = false
    @ViewState private var renameBoardDraft: String = ""
    @ViewState private var showRenameBoardPrompt: Bool = false
    @ViewState private var showDeleteBoardConfirm: Bool = false

    // Selection, marquee, drag & snap guides
    @ViewState var selectedNodeIds: Set<String> = []
    @ViewState private var isMarqueeMode: Bool = false
    @ViewState private var isPanningCanvas: Bool = false
    @ViewState private var marqueeOrigin: CGPoint? = nil
    @ViewState private var marqueeCurrent: CGPoint? = nil
    @ViewState private var groupDragDelta: CGSize = .zero
    @ViewState private var activeDraggingNodeId: String? = nil
    @ViewState private var activeDraggingMovingIds: Set<String> = []
    @ViewState private var guideX: Double? = nil
    @ViewState private var guideY: Double? = nil
    @ViewState private var isDropTargeted: Bool = false

    // Editing sticky note / frame
    @ViewState private var editingNodeId: String? = nil
    @ViewState private var editTitleDraft: String = ""
    @ViewState private var editNoteDraft: String = ""
    @ViewState private var editColorHexDraft: String = "#FEF08A"

    // SP-1 Spatial Atlas: Dim-in-Place filter, ⌥1..⌥9 landmarks, overview minimap (M), isolated 15 Hz zoom readout & one-way camera commands
    @ViewState private var showDimFilterBar: Bool = false
    @FocusState private var isDimFilterFocused: Bool
    @ViewState private var dimFilterDraft: String = ""
    @ViewState private var showLandmarksPopover: Bool = false
    @ViewState private var showAtlasMinimap: Bool = false
    @ViewState private var landmarkNameDraft: String = ""
    @ViewState private var pendingLandmarkFlight: AtlasViewportLandmark? = nil
    @ViewState private var pendingLandmarkFlightSeq: UInt64 = 0
    @ViewState private var pendingCameraCommand: AtlasCameraCommand? = nil
    @ViewState private var pendingCameraCommandSeq: UInt64 = 0
    @StateObject private var zoomReadoutStore = AtlasZoomReadoutStore()

    // Multi-step local Undo & Redo stacks for Moodboard node/board/connector mutations (⌘Z / ⇧⌘Z)
    private struct MoodboardUndoEntry {
        let boards: [MoodboardDoc]
        let activeBoardId: String?
        let connectorsByBoard: [String: [MoodboardConnector]]
        let label: String
    }
    @ViewState private var undoStack: [MoodboardUndoEntry] = []
    @ViewState private var redoStack: [MoodboardUndoEntry] = []

    // Local key & scroll-wheel monitors for ⌘V/⌘Z/⇧⌘Z/⌘A/⌘D/Arrows/Option-Scroll zoom
    @StateObject private var keyMonitor = TroveLocalKeyMonitor()
    @ViewState private var scrollMonitorBox = MoodboardScrollMonitorBox()
    @ViewState private var hostWindowRef = MoodboardHostWindowRef()

    private var currentLibKey: String {
        appState.libraryPath.isEmpty
            ? "default"
            : TrovePaths.libraryKey(for: URL(fileURLWithPath: appState.libraryPath))
    }

    var activeBoard: MoodboardDoc {
        let boards = appState.extendedMeta.doc.moodboards
        if let aid = appState.activeMoodboardId,
           let hit = boards.first(where: { $0.id == aid }) {
            return hit
        }
        return boards.first ?? MoodboardDoc(id: "default", name: TroveL10n.t("moodboard.default_name", fallback: "默认情绪板"), items: [])
    }

    var selectedNodes: [MoodboardNode] {
        activeBoard.items.filter { selectedNodeIds.contains($0.id) }
    }

    private func isMetalAtlasActive(for board: MoodboardDoc) -> Bool {
        atlasStore.preferMetalCanvas && appState.mediaPipeline != nil && !board.items.isEmpty
    }

    private func sendMetalCameraCommand(_ command: AtlasCameraCommand) {
        pendingCameraCommand = command
        pendingCameraCommandSeq &+= 1
    }

    var body: some View {
        let board = activeBoard
        let boardCacheKey = BoardCacheKey(
            boardId: board.id,
            itemCount: board.items.count,
            metaRevision: appState.extendedMeta.revision,
            libraryPath: appState.libraryPath,
            layoutRevision: appState.layoutRevision,
            libRev: appState.libHandle?.rev ?? 0,
            vaultStateRevision: privacyVault.stateRevision
        )
        let sortedNodes = (cachedBoardKey == boardCacheKey)
            ? cachedSortedNodes
            : MoodboardNodeCacheBuilder.canvasNodes(for: board, appState: appState)
        let isWritable = appState.isWritable
        let readOnlyReason = appState.readOnlyReasonMessage
        let useMetal = isMetalAtlasActive(for: board)
        let o1BoardRevision: UInt64 = appState.extendedMeta.revision
            ^ (appState.layoutRevision &* 0x9E37_79B9_7F4A_7C15)
            ^ ((appState.libHandle?.rev ?? 0) &* 0xBF58_476D_1CE4_E5B9)
            ^ (privacyVault.stateRevision &* 0x94D0_49BB_1331_11EB)

        GeometryReader { geo in
            let paneW = max(240.0, geo.size.width)
            let paneH = max(160.0, geo.size.height)

            ZStack(alignment: .top) {
                ZStack(alignment: .topLeading) {
                    if board.items.isEmpty {
                        Color(nsColor: .underPageBackgroundColor)
                            .overlay(
                                MoodboardDotGrid(scale: canvasScale, offset: canvasOffset)
                                    .opacity(0.28)
                                    .allowsHitTesting(false)
                            )
                        emptyBoardView(board: board, size: geo.size)
                    } else if useMetal {
                        // Single authoritative Metal 120 Hz host: ZERO SwiftUI pinch/drag competition & strictly clipped inside canvas pane
                        MetalAtlasCanvasRepresentable(
                            appState: appState,
                            zoomReadoutStore: zoomReadoutStore,
                            boardId: board.id,
                            boardRevision: o1BoardRevision,
                            nodes: sortedNodes,
                            edges: atlasStore.edges(forBoardId: board.id),
                            anchorNodeIds: atlasStore.anchors(forBoardId: board.id),
                            dimMatchedNodeIds: atlasStore.dimFilterMatchedNodeIds,
                            selectedNodeIds: selectedNodeIds,
                            isMarqueeMode: isMarqueeMode,
                            isWritable: isWritable,
                            pendingLandmarkFlight: pendingLandmarkFlight,
                            pendingLandmarkFlightSeq: pendingLandmarkFlightSeq,
                            pendingCameraCommand: pendingCameraCommand,
                            pendingCameraCommandSeq: pendingCameraCommandSeq,
                            callbacks: makeAtlasCallbacks(for: board)
                        )
                        .frame(width: paneW, height: paneH)
                        .clipped()
                    } else {
                        let boardConnectors = connectorStore.connectors(forBoardId: board.id, libKey: currentLibKey)
                        let nodesById = Dictionary(uniqueKeysWithValues: sortedNodes.map { ($0.id, $0) })

                        ZStack(alignment: .topLeading) {
                            Color(nsColor: .underPageBackgroundColor)
                                .overlay(
                                    MoodboardDotGrid(scale: canvasScale, offset: canvasOffset)
                                        .opacity(0.28)
                                        .allowsHitTesting(false)
                                )
                                .contentShape(Rectangle())
                                .simultaneousGesture(
                                    TapGesture().onEnded {
                                        selectedNodeIds.removeAll()
                                    }
                                )
                                .gesture(
                                    DragGesture(minimumDistance: 2, coordinateSpace: .named(MoodboardCoordinateSpace.viewport))
                                        .onChanged { val in
                                            let shiftDown = NSEvent.modifierFlags.contains(.shift)
                                            if marqueeOrigin != nil {
                                                marqueeCurrent = val.location
                                                updateMarqueeSelection(board: board)
                                            } else if isPanningCanvas {
                                                canvasOffset = CGSize(
                                                    width: dragStartOffset.width + val.translation.width,
                                                    height: dragStartOffset.height + val.translation.height
                                                )
                                            } else if isMarqueeMode || shiftDown {
                                                marqueeOrigin = val.startLocation
                                                marqueeCurrent = val.location
                                                updateMarqueeSelection(board: board)
                                            } else {
                                                isPanningCanvas = true
                                                canvasOffset = CGSize(
                                                    width: dragStartOffset.width + val.translation.width,
                                                    height: dragStartOffset.height + val.translation.height
                                                )
                                            }
                                        }
                                        .onEnded { val in
                                            if marqueeOrigin != nil {
                                                marqueeCurrent = val.location
                                                updateMarqueeSelection(board: board)
                                                marqueeOrigin = nil
                                                marqueeCurrent = nil
                                            } else if isPanningCanvas {
                                                let finalOffset = CGSize(
                                                    width: dragStartOffset.width + val.translation.width,
                                                    height: dragStartOffset.height + val.translation.height
                                                )
                                                canvasOffset = finalOffset
                                                dragStartOffset = finalOffset
                                                isPanningCanvas = false
                                            }
                                        }
                                )

                            ZStack(alignment: .topLeading) {
                                ForEach(sortedNodes) { node in
                                    let isSelected = selectedNodeIds.contains(node.id)
                                    let isMoving = activeDraggingNodeId != nil && (activeDraggingMovingIds.contains(node.id) || activeDraggingNodeId == node.id)
                                    let effectiveDrag = isMoving ? groupDragDelta : .zero
                                    let isDimmed = (atlasStore.dimFilterMatchedNodeIds != nil)
                                        && !(atlasStore.dimFilterMatchedNodeIds?.contains(node.id) ?? false)

                                    MoodboardNodeView(
                                        boardId: board.id,
                                        node: node,
                                        resolutionScale: settledCanvasScale,
                                        resolvedPaths: cachedImagePaths[node.itemId],
                                        isSelected: isSelected,
                                        singleSelection: selectedNodeIds.count == 1,
                                        isWritable: isWritable,
                                        readOnlyReason: readOnlyReason,
                                        externalDragDelta: effectiveDrag,
                                        dragCoordinateSpaceName: MoodboardCoordinateSpace.viewport,
                                        liveScaleProvider: { canvasScale },
                                        onSelect: { toggleMulti in
                                            if toggleMulti {
                                                if selectedNodeIds.contains(node.id) {
                                                    selectedNodeIds.remove(node.id)
                                                } else {
                                                    selectedNodeIds.insert(node.id)
                                                }
                                            } else if !selectedNodeIds.contains(node.id) {
                                                selectedNodeIds = [node.id]
                                            }
                                        },
                                        onEditText: {
                                            beginEditingNode(node)
                                        },
                                        onOpenLightbox: {
                                            guard !appState.isItemHiddenInLockedVault(itemId: node.itemId) else { return }
                                            if let idx = appState.itemIndex(forItemId: node.itemId) {
                                                appState.openLightbox(itemIdx: idx)
                                            }
                                        },
                                        onDoubleClickImage: {
                                            guard !appState.isItemHiddenInLockedVault(itemId: node.itemId) else { return }
                                            if let idx = appState.itemIndex(forItemId: node.itemId) {
                                                appState.performAssetOpenTrigger(.doubleClick, targetItemIdx: idx)
                                            }
                                        },
                                        onJumpBackToBook: {
                                            guard !appState.isItemHiddenInLockedVault(itemId: node.itemId) else { return }
                                            MoodboardPageExcerptService.jumpBackToBook(node: node, appState: appState)
                                        },
                                        onCopySwatchHex: { hex in
                                            TrovePasteboard.copy(hex)
                                            appState.showToast(TroveL10n.f("moodboard.toast.copied_swatch", fallback: "已复制主色 %@", hex))
                                        },
                                        onDragChanged: { rawDx, rawDy in
                                            handleNodeDragChanged(board: activeBoard, leadNode: node, rawDx: rawDx, rawDy: rawDy)
                                        },
                                        onDragEnded: { rawDx, rawDy in
                                            commitActiveDrag(board: activeBoard, leadNode: node, rawDx: rawDx, rawDy: rawDy)
                                        },
                                        onResizeCommit: { newW, newH in
                                            commitResize(board: activeBoard, nodeId: node.id, newW: newW, newH: newH)
                                        },
                                        onNodeAction: { action in
                                            applyNodeAction(action, to: [node.id], in: activeBoard)
                                        }
                                    )
                                    .equatable()
                                    .opacity(isDimmed ? 0.22 : 1.0)
                                    .saturation(isDimmed ? 0.25 : 1.0)
                                }

                                // Curved Bezier Node Connectors Overlay (fallback mode)
                                if !boardConnectors.isEmpty {
                                    ForEach(boardConnectors) { conn in
                                        if let a = nodesById[conn.fromNodeId], let b = nodesById[conn.toNodeId] {
                                            let aOff = (activeDraggingNodeId != nil && activeDraggingMovingIds.contains(a.id)) ? groupDragDelta : .zero
                                            let bOff = (activeDraggingNodeId != nil && activeDraggingMovingIds.contains(b.id)) ? groupDragDelta : .zero
                                            let p0 = CGPoint(x: a.x + a.w * 0.5 + Double(aOff.width), y: a.y + a.h * 0.5 + Double(aOff.height))
                                            let p1 = CGPoint(x: b.x + b.w * 0.5 + Double(bOff.width), y: b.y + b.h * 0.5 + Double(bOff.height))
                                            let dx = p1.x - p0.x
                                            let dy = p1.y - p0.y
                                            let ctrl = max(40.0, min(180.0, hypot(dx, dy) * 0.32))
                                            let cp1 = CGPoint(x: p0.x + (dx >= 0 ? ctrl : -ctrl), y: p0.y)
                                            let cp2 = CGPoint(x: p1.x - (dx >= 0 ? ctrl : -ctrl), y: p1.y)
                                            let lineColor = Self.colorFromHex(conn.colorHex)

                                            Path { path in
                                                path.move(to: p0)
                                                path.addCurve(to: p1, control1: cp1, control2: cp2)
                                            }
                                            .stroke(lineColor.opacity(0.85), style: StrokeStyle(lineWidth: 2.2 / max(0.4, canvasScale), lineCap: .round))
                                            .allowsHitTesting(false)

                                            Path { path in
                                                let angle = atan2(p1.y - cp2.y, p1.x - cp2.x)
                                                let headLen = 10.0 / max(0.5, Double(canvasScale))
                                                let spread = 0.45
                                                path.move(to: p1)
                                                path.addLine(to: CGPoint(x: p1.x - headLen * cos(angle - spread), y: p1.y - headLen * sin(angle - spread)))
                                                path.addLine(to: CGPoint(x: p1.x - headLen * cos(angle + spread), y: p1.y - headLen * sin(angle + spread)))
                                                path.closeSubpath()
                                            }
                                            .fill(lineColor.opacity(0.92))
                                            .allowsHitTesting(false)
                                        }
                                    }
                                }

                                // Snap alignment guides (canvas coordinates)
                                if let gx = guideX {
                                    Path { p in
                                        p.move(to: CGPoint(x: gx, y: -4000))
                                        p.addLine(to: CGPoint(x: gx, y: 6000))
                                    }
                                    .stroke(Color.cyan.opacity(0.85), style: StrokeStyle(lineWidth: 1 / max(0.3, canvasScale), dash: [4, 3]))
                                    .allowsHitTesting(false)
                                }
                                if let gy = guideY {
                                    Path { p in
                                        p.move(to: CGPoint(x: -4000, y: gy))
                                        p.addLine(to: CGPoint(x: 6000, y: gy))
                                    }
                                    .stroke(Color.cyan.opacity(0.85), style: StrokeStyle(lineWidth: 1 / max(0.3, canvasScale), dash: [4, 3]))
                                    .allowsHitTesting(false)
                                }
                            }
                            .scaleEffect(canvasScale, anchor: .topLeading)
                            .offset(canvasOffset)
                        }
                        .troveMagnifyGesture(
                            simultaneous: true,
                            onChanged: { mag in
                                if pinchStartOffset == nil {
                                    pinchStartOffset = canvasOffset
                                    scaleBase = canvasScale
                                }
                                let startScale = max(0.25, scaleBase)
                                let startOffset = pinchStartOffset ?? canvasOffset
                                let clamped = min(3.0, max(0.25, startScale * mag))
                                let ratio = clamped / startScale
                                let vx = geo.size.width * 0.5
                                let vy = geo.size.height * 0.5
                                canvasScale = clamped
                                zoomReadoutStore.zoomPercent = Int((clamped * 100.0).rounded())
                                canvasOffset = CGSize(
                                    width: vx - (vx - startOffset.width) * ratio,
                                    height: vy - (vy - startOffset.height) * ratio
                                )
                            },
                            onEnded: { _ in
                                scaleBase = canvasScale
                                settledCanvasScale = canvasScale
                                dragStartOffset = canvasOffset
                                pinchStartOffset = nil
                            }
                        )
                    }

                    // Marquee overlay (viewport coordinates, SwiftUI fallback)
                    if let rect = currentMarqueeRect {
                        Rectangle()
                            .fill(Color.accentColor.opacity(0.14))
                            .overlay(
                                Rectangle()
                                    .strokeBorder(Color.accentColor.opacity(0.85), lineWidth: 1)
                            )
                            .frame(width: rect.width, height: rect.height)
                            .offset(x: rect.minX, y: rect.minY)
                            .allowsHitTesting(false)
                    }

                    // Drop target highlight ring
                    if isDropTargeted {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 3, dash: [8, 5]))
                            .padding(12)
                            .allowsHitTesting(false)
                    }
                }
                .frame(width: paneW, height: paneH)
                .coordinateSpace(name: MoodboardCoordinateSpace.viewport)
                .clipped()
                .onAppear {
                    if geo.size.width > 10 && geo.size.height > 10 {
                        viewportSize = geo.size
                    }
                }
                .troveOnChange(of: geo.size) { _, nextSize in
                    if nextSize.width > 10 && nextSize.height > 10 {
                        viewportSize = nextSize
                    }
                }
                .onDrop(of: [AssetDrop.type, .fileURL, .plainText], isTargeted: $isDropTargeted) { providers in
                    handleDrop(providers: providers, board: board, viewportSize: geo.size)
                }

                // Top Floating Liquid Glass Control Bar (strictly bounded to `paneW`, 0 clipping at both ends)
                VStack(spacing: 8) {
                    topToolbar(board: board, availableWidth: paneW)
                    if showDimFilterBar || !atlasStore.dimFilterQuery.isEmpty {
                        dimInPlaceFilterPill(board: board)
                    }
                }
                .padding(.horizontal, paneW < 520 ? 8 : 12)
                .padding(.top, 10)
                .frame(width: paneW)

                // Bottom Floating Selection Action Bar (when >= 1 node selected)
                if !selectedNodes.isEmpty {
                    VStack {
                        Spacer()
                        selectionHudBar(board: board)
                            .padding(.bottom, hasAmbientAudioDock ? 74 : 16)
                    }
                    .frame(width: paneW, height: paneH)
                    .allowsHitTesting(true)
                }

                // W12: Spatial Atlas Interactive Overview Minimap (M toggle) with live frustum & clickable ⌥1..⌥9 landmark pins
                if showAtlasMinimap && !sortedNodes.isEmpty {
                    VStack {
                        Spacer()
                        HStack {
                            Spacer()
                            AtlasOverviewMinimapView(
                                zoomReadoutStore: zoomReadoutStore,
                                nodes: sortedNodes,
                                selectedNodeIds: selectedNodeIds,
                                landmarks: atlasStore.landmarks(forBoardId: board.id),
                                fallbackScale: Double(canvasScale),
                                fallbackOffset: canvasOffset,
                                viewportSize: CGSize(width: paneW, height: paneH),
                                onNavigateToWorld: { targetCamX, targetCamY in
                                    let z = zoomReadoutStore.hasLiveCamera ? zoomReadoutStore.liveZoom : max(0.08, Double(canvasScale))
                                    if isMetalAtlasActive(for: board) {
                                        sendMetalCameraCommand(.setCamera(camX: targetCamX, camY: targetCamY, zoom: z, animated: true))
                                    } else {
                                        let nextOff = CGSize(width: -targetCamX * z, height: -targetCamY * z)
                                        canvasOffset = nextOff
                                        dragStartOffset = nextOff
                                    }
                                },
                                onSelectLandmark: { slot in
                                    jumpToLandmark(slot: slot, board: board)
                                },
                                onClose: {
                                    showAtlasMinimap = false
                                }
                            )
                            .padding(.trailing, 14)
                            .padding(.bottom, hasAmbientAudioDock ? 74 : 16)
                        }
                    }
                    .frame(width: paneW, height: paneH)
                    .allowsHitTesting(true)
                }
            }
            .frame(width: paneW, height: paneH, alignment: .top)
            .clipped()
        }
        .clipped()
        .onReceive(
            AmbientAudioEngine.shared.$currentAssetId
                .map { $0 != nil }
                .removeDuplicates()
        ) { hasDock in
            hasAmbientAudioDock = hasDock
        }
        .background(
            MoodboardWindowAccessor(ref: hostWindowRef)
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
        )
        .onAppear {
            if appState.extendedMeta.doc.moodboards.isEmpty {
                if appState.isWritable {
                    let b = appState.extendedMeta.ensureDefaultMoodboard()
                    appState.activeMoodboardId = b.id
                }
            } else if appState.activeMoodboardId == nil {
                appState.activeMoodboardId = appState.extendedMeta.doc.moodboards.first?.id
            }
            refreshBoardCache(for: boardCacheKey, board: activeBoard)
            atlasStore.bindLibrary(
                libKey: currentLibKey,
                boardId: activeBoard.id,
                lib: appState.libHandle,
                isWritable: appState.isWritable
            )
            installKeyMonitor()
            installScrollWheelMonitor()
        }
        .troveOnChange(of: boardCacheKey) { _, nextKey in
            refreshBoardCache(for: nextKey, board: activeBoard)
            atlasStore.bindLibrary(
                libKey: currentLibKey,
                boardId: activeBoard.id,
                lib: appState.libHandle,
                isWritable: appState.isWritable
            )
            if !dimFilterDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                atlasStore.updateDimFilter(query: dimFilterDraft, board: activeBoard, appState: appState)
            }
        }
        .troveOnChange(of: appState.libraryPath) { _, _ in
            colorArrangeTask?.cancel()
            colorArrangeTask = nil
            semanticWorkbenchTask?.cancel()
            semanticWorkbenchTask = nil
            isSemanticWorkbenchBusy = false
            undoStack.removeAll()
            redoStack.removeAll()
            selectedNodeIds.removeAll()
            cachedImagePaths.removeAll()
            cachedPathsLibKey = ""
            cachedBoardKey = nil
        }
        .onReceive(NotificationCenter.default.publisher(for: .troveMoodboardWillMutateFromFloating)) { note in
            let label = (note.userInfo?["label"] as? String)
                ?? TroveL10n.t("moodboard.undo.floating_edit", fallback: "悬浮参考板编辑")
            pushUndoSnapshot(label: label)
        }
        .onReceive(NotificationCenter.default.publisher(for: .troveMoodboardUndoRequested)) { note in
            if let targetWin = note.object as? NSWindow, let ownWin = hostWindowRef.window, targetWin !== ownWin {
                return
            }
            if !undoStack.isEmpty {
                performLocalUndo()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .troveMoodboardRedoRequested)) { note in
            if let targetWin = note.object as? NSWindow, let ownWin = hostWindowRef.window, targetWin !== ownWin {
                return
            }
            if !redoStack.isEmpty {
                performLocalRedo()
            }
        }
        .onDisappear {
            colorArrangeTask?.cancel()
            colorArrangeTask = nil
            semanticWorkbenchTask?.cancel()
            semanticWorkbenchTask = nil
            isSemanticWorkbenchBusy = false
            removeKeyMonitor()
            removeScrollWheelMonitor()
        }
        .sheet(isPresented: $showReferences, onDismiss: { startSemanticPreview = false }) {
            referencePanel(board: activeBoard, paths: cachedImagePaths)
        }
        .sheet(item: $backfill) { results in
            MoodboardBackfillView(state: appState, results: results, add: addReferenceAssets)
        }
        .sheet(item: $linkReview) { review in
            MoodboardLinkReviewView(
                appState: appState, review: review,
                locate: { node in linkReview = nil; locateNode(node) },
                replace: { node, id in replaceLink(node: node, with: id, review: review) },
                close: { linkReview = nil },
                allowBlanks: {
                    linkReview = nil
                    guard activeBoard.id == review.boardID else { return }
                    checkBoard(activeBoard, purpose: review.purpose, allowed: Set(review.missing.map(\.id)))
                }
            )
        }
        .sheet(isPresented: $showNewBoardPrompt) {
            TextInputSheet(
                title: TroveL10n.t("moodboard.s2.sheet.new_title", fallback: "新建情绪板"),
                placeholder: TroveL10n.t("moodboard.s2.sheet.board_name_ph", fallback: "画板名称"),
                confirmTitle: TroveL10n.t("moodboard.s2.btn.create", fallback: "创建"),
                width: 320,
                allowEmpty: true,
                text: $newBoardName,
                onCancel: { showNewBoardPrompt = false },
                onConfirm: {
                    guard appState.guardWritableForLibraryMutation() else {
                        showNewBoardPrompt = false
                        return
                    }
                    let trimmed = newBoardName.trimmingCharacters(in: .whitespacesAndNewlines)
                    let nb = MoodboardDoc(
                        id: "mb_\(UUID().uuidString.prefix(8))",
                        name: trimmed.isEmpty ? TroveL10n.t("moodboard.s2.new_board_fallback", fallback: "新情绪板") : trimmed,
                        items: []
                    )
                    pushUndoSnapshot(label: TroveL10n.f("moodboard.s2.undo.create_board", fallback: "新建画板「%@」", nb.name))
                    _ = appState.extendedMeta.upsertMoodboard(nb)
                    appState.activeMoodboardId = nb.id
                    selectedNodeIds.removeAll()
                    showNewBoardPrompt = false
                }
            )
        }
        .sheet(isPresented: $showRenameBoardPrompt) {
            TextInputSheet(
                title: TroveL10n.t("moodboard.s2.sheet.rename_title", fallback: "重命名情绪板"),
                placeholder: TroveL10n.t("moodboard.s2.sheet.rename_ph", fallback: "输入新的画板名称"),
                confirmTitle: TroveL10n.t("moodboard.s2.btn.save", fallback: "保存"),
                width: 320,
                allowEmpty: false,
                text: $renameBoardDraft,
                onCancel: { showRenameBoardPrompt = false },
                onConfirm: {
                    guard appState.guardWritableForLibraryMutation() else {
                        showRenameBoardPrompt = false
                        return
                    }
                    let trimmed = renameBoardDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { return }
                    var updated = activeBoard
                    pushUndoSnapshot(label: TroveL10n.t("moodboard.s2.undo.rename_board", fallback: "重命名画板"))
                    updated.name = trimmed
                    _ = appState.extendedMeta.upsertMoodboard(updated)
                    showRenameBoardPrompt = false
                    appState.showToast(TroveL10n.f("moodboard.s2.toast.renamed_board", fallback: "已将画板重命名为「%@」", trimmed))
                }
            )
        }
        .sheet(isPresented: Binding(
            get: { editingNodeId != nil },
            set: { if !$0 { editingNodeId = nil } }
        )) {
            nodeTextEditorSheet(board: activeBoard)
        }
        .alert(TroveL10n.f("moodboard.s2.alert.delete_title", fallback: "删除情绪板「%@」？", activeBoard.name), isPresented: $showDeleteBoardConfirm) {
            Button(TroveL10n.t("moodboard.s2.alert.delete_confirm", fallback: "删除画板"), role: .destructive) {
                deleteCurrentBoard()
            }
            Button(TroveL10n.t("moodboard.s2.btn.cancel", fallback: "取消"), role: .cancel) {}
        } message: {
            Text(TroveL10n.t("moodboard.s2.alert.delete_msg", fallback: "仅删除该画板排布与便签，不会删除资源库中的任何原始素材。"))
        }
    }

    // MARK: - Top Toolbar (Single-Row Compact Liquid Glass, Responsive to Narrow Panes)

    private func topToolbar(board: MoodboardDoc, availableWidth: CGFloat) -> some View {
        let isCompact = availableWidth < 620
        let isNarrow = availableWidth < 520
        let isUltraCompact = availableWidth < 400
        let outerInset: CGFloat = isNarrow ? 16 : 24
        let innerBudget = max(220, availableWidth - outerInset)
        let trailingReserve: CGFloat = isUltraCompact ? 204 : (isNarrow ? 236 : (isCompact ? 318 : 500))
        let boardPillMaxW = max(92, min(230, innerBudget - trailingReserve - 6))
        let boardTitleMaxW = max(42, min(176, boardPillMaxW - (isNarrow ? 54 : 66)))
        let useMetal = isMetalAtlasActive(for: board)
        let candidateCount = appState.moodboardCandidateSelectionCount
        let lmCount = atlasStore.landmarks(forBoardId: board.id).count

        return HStack(spacing: isNarrow ? 6 : 8) {
            // 1. Board Switcher Pill (dynamic maxWidth + tail ellipsis so both ends stay 100% unclipped)
            Menu {
                Button { showReferences = true } label: {
                    Label(ReferenceText.t("panel"), systemImage: "rectangle.3.group")
                }
                Divider()
                ForEach(appState.extendedMeta.doc.moodboards) { b in
                    Button {
                        appState.activeMoodboardId = b.id
                        selectedNodeIds.removeAll()
                    } label: {
                        HStack {
                            Text("\(b.name) (\(b.items.count))")
                            if b.id == board.id {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
                Divider()
                Button {
                    newBoardName = ""
                    showNewBoardPrompt = true
                } label: {
                    Label(TroveL10n.t("moodboard.s2.menu.new_board", fallback: "新建情绪板…"), systemImage: "plus")
                }
                .disabled(!appState.isWritable)
                Button {
                    renameBoardDraft = board.name
                    showRenameBoardPrompt = true
                } label: {
                    Label(TroveL10n.t("moodboard.s2.menu.rename_board", fallback: "重命名当前画板…"), systemImage: "pencil")
                }
                .disabled(!appState.isWritable)
                Button {
                    duplicateBoard(board)
                } label: {
                    Label(TroveL10n.t("moodboard.s2.menu.duplicate_board", fallback: "复制当前画板"), systemImage: "plus.square.on.square")
                }
                .disabled(!appState.isWritable)
                Divider()
                Button(role: .destructive) {
                    showDeleteBoardConfirm = true
                } label: {
                    Label(TroveL10n.t("moodboard.s2.menu.delete_board", fallback: "删除当前画板…"), systemImage: "trash")
                }
                .disabled(!appState.isWritable)
            } label: {
                HStack(spacing: isNarrow ? 4 : 6) {
                    Image(systemName: "rectangle.3.group")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(board.name)
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: boardTitleMaxW, alignment: .leading)
                    if !isUltraCompact {
                        Text("\(board.items.count)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .fixedSize()
                    }
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .padding(.horizontal, isNarrow ? 8 : 10)
                .padding(.vertical, 6)
                .frame(height: 32)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .frame(maxWidth: boardPillMaxW, alignment: .leading)
            .troveGlassCapsule(interactive: true)
            .accessibilityLabel(TroveL10n.f("moodboard.s2.board_menu.a11y", fallback: "切换或管理情绪板，当前为 %@", board.name))

            Spacer(minLength: 4)

            TroveGlassContainer(spacing: isNarrow ? 5 : 6) {
                HStack(spacing: isNarrow ? 5 : 6) {
                    // 2. Primary Action Pill (Strictly Single-Row, Responsive to 980×640 Compact Panes)
                    HStack(spacing: isNarrow ? 2 : 4) {
                        if !isCompact && candidateCount > 0 {
                            Button {
                                addSelection(to: board)
                            } label: {
                                Label(
                                    TroveL10n.f("moodboard.s2.toolbar.selected_count", fallback: "已选 (%lld)", candidateCount),
                                    systemImage: "plus.rectangle.on.rectangle"
                                )
                                .font(.caption.weight(.medium))
                                .lineLimit(1)
                                .fixedSize()
                                .foregroundStyle(appState.isWritable ? Color.accentColor : Color.secondary)
                                .padding(.horizontal, 8)
                                .frame(height: 24)
                            }
                            .buttonStyle(.plain)
                            .disabled(!appState.isWritable)
                            .opacity(appState.isWritable ? 1.0 : 0.45)
                            .help(
                                appState.isWritable
                                    ? TroveL10n.f("moodboard.s2.toolbar.add_selected_help_n", fallback: "将图库中已选中的 %lld 项素材添加到当前画板", candidateCount)
                                    : appState.readOnlyReasonMessage
                            )
                            .accessibilityLabel(TroveL10n.t("moodboard.s2.toolbar.add_selected_a11y", fallback: "添加图库中已选素材到情绪板"))

                            Divider().frame(height: 14)
                        }

                        // Insert Menu (Always visible; includes Add Selected + Note + Frame + Swatch + Paste)
                        Menu {
                            Button {
                                addSelection(to: board)
                            } label: {
                                Label(
                                    candidateCount > 0
                                        ? TroveL10n.f("moodboard.s2.toolbar.selected_count", fallback: "已选 (%lld)", candidateCount)
                                        : TroveL10n.t("moodboard.s2.toolbar.add_selected", fallback: "添加已选"),
                                    systemImage: "plus.rectangle.on.rectangle"
                                )
                            }
                            .disabled(!appState.canAddSelectionToMoodboard || !appState.isWritable)
                            Divider()
                            Button {
                                addNoteNode(to: board)
                            } label: {
                                Label(TroveL10n.t("moodboard.s2.insert.note", fallback: "添加便签文字"), systemImage: "note.text")
                            }
                            Button {
                                addFrameNode(to: board)
                            } label: {
                                Label(TroveL10n.t("moodboard.s2.insert.frame", fallback: "添加分组框"), systemImage: "rectangle.dashed")
                            }
                            Button {
                                addDominantSwatchNode(to: board)
                            } label: {
                                Label(TroveL10n.t("moodboard.s2.insert.swatch", fallback: "提取画板主色卡"), systemImage: "paintpalette")
                            }
                            Divider()
                            Button {
                                pasteOntoBoard(board)
                            } label: {
                                Label(TroveL10n.t("moodboard.s2.insert.paste", fallback: "粘贴剪贴板到画板 (⌘V)"), systemImage: "doc.on.clipboard")
                            }
                        } label: {
                            Group {
                                if isNarrow {
                                    Image(systemName: "plus.circle")
                                        .font(.caption.weight(.semibold))
                                        .frame(width: 24, height: 24)
                                } else {
                                    Label(TroveL10n.t("moodboard.s2.toolbar.insert", fallback: "插入"), systemImage: "plus.circle")
                                        .font(.caption.weight(.medium))
                                        .lineLimit(1)
                                        .fixedSize()
                                        .padding(.horizontal, 6)
                                        .frame(height: 24)
                                }
                            }
                        }
                        .menuStyle(.borderlessButton)
                        .menuIndicator(isNarrow ? .hidden : .visible)
                        .fixedSize()
                        .disabled(!appState.isWritable)
                        .opacity(appState.isWritable ? 1.0 : 0.45)
                        .help(appState.isWritable ? TroveL10n.t("moodboard.s2.toolbar.insert_help", fallback: "插入便签、分组框、自动主色卡或粘贴素材") : appState.readOnlyReasonMessage)
                        .accessibilityLabel(TroveL10n.t("moodboard.s2.toolbar.insert_a11y", fallback: "插入情绪板元素"))

                        Divider().frame(height: 14)

                        // Undo / Redo
                        Button {
                            performLocalUndo()
                        } label: {
                            Image(systemName: "arrow.uturn.backward")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle((undoStack.isEmpty || !appState.isWritable) ? Color.secondary.opacity(0.45) : Color.primary)
                                .frame(width: isNarrow ? 22 : 24, height: 24)
                        }
                        .buttonStyle(.plain)
                        .disabled(undoStack.isEmpty || !appState.isWritable)
                        .accessibilityLabel(TroveL10n.t("moodboard.undo.a11y", fallback: "撤销画板编辑"))
                        .help(undoStack.last.map { TroveL10n.f("moodboard.undo.help_label", fallback: "撤销：%@ (⌘Z)", $0.label) } ?? TroveL10n.t("moodboard.undo.help", fallback: "撤销画板编辑 (⌘Z)"))

                        Button {
                            performLocalRedo()
                        } label: {
                            Image(systemName: "arrow.uturn.forward")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle((redoStack.isEmpty || !appState.isWritable) ? Color.secondary.opacity(0.45) : Color.primary)
                                .frame(width: isNarrow ? 22 : 24, height: 24)
                        }
                        .buttonStyle(.plain)
                        .disabled(redoStack.isEmpty || !appState.isWritable)
                        .accessibilityLabel(TroveL10n.t("moodboard.redo.a11y", fallback: "重做画板编辑"))
                        .help(redoStack.last.map { TroveL10n.f("moodboard.redo.help_label", fallback: "重做：%@ (⇧⌘Z)", $0.label) } ?? TroveL10n.t("moodboard.redo.help", fallback: "重做画板编辑 (⇧⌘Z)"))

                        if !isNarrow {
                            Divider().frame(height: 14)

                            // Marquee Mode Toggle
                            Button {
                                isMarqueeMode.toggle()
                            } label: {
                                Image(systemName: isMarqueeMode ? "rectangle.dashed.and.paperclip" : "cursorarrow.and.square.on.square.dashed")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(isMarqueeMode ? Color.accentColor : Color.secondary)
                                    .frame(width: 26, height: 24)
                                    .background(
                                        isMarqueeMode ? Color.accentColor.opacity(0.16) : Color.clear,
                                        in: Capsule()
                                    )
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(TroveL10n.t("moodboard.s2.marquee.a11y", fallback: "切换框选多选模式"))
                            .help(
                                isMarqueeMode
                                    ? TroveL10n.t("moodboard.s2.marquee.help_on", fallback: "框选模式已开启（也可随时按住 Shift 框选）")
                                    : TroveL10n.t("moodboard.s2.marquee.help_off", fallback: "切换框选多选模式（也可按住 Shift 框选）")
                            )
                        }

                        if !isCompact {
                            Divider().frame(height: 14)

                            // Smart Arrange & Spatial Intelligence Menu (consolidates 4 wide buttons cleanly into 1 crisp menu)
                            Menu {
                                Button {
                                    arrangeByColorTone(board: board)
                                } label: {
                                    Label(TroveL10n.t("moodboard.s2.toolbar.arrange_color", fallback: "按色调"), systemImage: "paintpalette")
                                }
                                .disabled(board.items.isEmpty || !appState.isWritable)

                                Button {
                                    startSemanticPreview = true
                                    showReferences = true
                                } label: {
                                    Label(TroveL10n.t("moodboard.v095.toolbar.semantic_cluster", fallback: "语义聚簇"), systemImage: "sparkles.rectangle.stack")
                                }
                                .disabled(board.items.count < 2 || !appState.isWritable || isSemanticWorkbenchBusy)

                                Button {
                                    findSimilarFromBoardCentroid(board: board, selectedOnly: false)
                                } label: {
                                    Label(TroveL10n.t("moodboard.v095.toolbar.centroid_search", fallback: "质心反查"), systemImage: "sparkle.magnifyingglass")
                                }
                                .disabled(board.items.isEmpty || isSemanticWorkbenchBusy)

                                Button {
                                    runAnchorConstrainedProjection(board: board)
                                } label: {
                                    Label(TroveL10n.t("atlas.toolbar.anchor_project", fallback: "锚点投影"), systemImage: "point.3.filled.connected.trianglepath.dotted")
                                }
                                .disabled(board.items.count < 2 || !appState.isWritable || atlasStore.isProjecting)
                            } label: {
                                HStack(spacing: 4) {
                                    if isSemanticWorkbenchBusy || atlasStore.isProjecting {
                                        ProgressView().controlSize(.mini)
                                    } else {
                                        Image(systemName: "sparkles")
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(Color.accentColor)
                                    }
                                    Text(TroveL10n.t("moodboard.v100.toolbar.smart_arrange", fallback: "智能排布"))
                                        .font(.caption.weight(.medium))
                                        .lineLimit(1)
                                }
                                .fixedSize()
                                .padding(.horizontal, 6)
                                .frame(height: 24)
                            }
                            .menuStyle(.borderlessButton)
                            .fixedSize()
                            .help(TroveL10n.t("moodboard.v095.toolbar.semantic_cluster_help", fallback: "按色调排布、语义聚簇、质心反查与锚点投影"))
                            .accessibilityLabel(TroveL10n.t("moodboard.v100.toolbar.smart_arrange", fallback: "智能排布"))

                            // Dim-in-Place Filter Toggle
                            Button {
                                showDimFilterBar.toggle()
                                if showDimFilterBar {
                                    DispatchQueue.main.async { isDimFilterFocused = true }
                                } else {
                                    isDimFilterFocused = false
                                    if dimFilterDraft.isEmpty {
                                        atlasStore.clearDimFilter()
                                    }
                                }
                            } label: {
                                Image(systemName: (showDimFilterBar || atlasStore.dimFilterMatchedNodeIds != nil) ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle((showDimFilterBar || atlasStore.dimFilterMatchedNodeIds != nil) ? Color.accentColor : Color.secondary)
                                    .frame(width: 24, height: 24)
                            }
                            .buttonStyle(.plain)
                            .help(TroveL10n.t("atlas.toolbar.dim_filter_help", fallback: "保位过滤（原位压暗未命中节点，绝不重排坐标 · ⌘F）"))
                            .accessibilityLabel(TroveL10n.t("atlas.toolbar.dim_filter_a11y", fallback: "展开保位过滤栏"))

                            // Landmarks Popover
                            Button {
                                showLandmarksPopover.toggle()
                            } label: {
                                Image(systemName: lmCount > 0 ? "bookmark.fill" : "bookmark")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(lmCount > 0 ? Color.accentColor : Color.secondary)
                                    .frame(width: 24, height: 24)
                            }
                            .buttonStyle(.plain)
                            .help(TroveL10n.t("atlas.toolbar.landmarks_help", fallback: "视口空间地标（⌥1..⌥9 瞬跳 · ⌃⌥1..9 保存）"))
                            .accessibilityLabel(TroveL10n.t("atlas.toolbar.landmarks_a11y", fallback: "管理视口空间地标"))
                            .popover(isPresented: $showLandmarksPopover, arrowEdge: .bottom) {
                                landmarksPopoverView(board: board)
                            }

                            // W12: Spatial Atlas Overview Minimap Toggle (M)
                            Button {
                                showAtlasMinimap.toggle()
                            } label: {
                                Image(systemName: showAtlasMinimap ? "map.fill" : "map")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(showAtlasMinimap ? Color.accentColor : Color.secondary)
                                    .frame(width: 24, height: 24)
                            }
                            .buttonStyle(.plain)
                            .help(TroveL10n.t("atlas.toolbar.minimap_help", fallback: "空间缩略图总览与地标图钉 (M)"))
                            .accessibilityLabel(TroveL10n.t("atlas.toolbar.minimap_a11y", fallback: "切换空间缩略图总览"))

                            Divider().frame(height: 14)

                            // Export Menu
                            Menu {
                                Button {
                                    checkBoard(board, purpose: .check)
                                } label: {
                                    Label(TroveL10n.t("delivery.board.check", fallback: "检查图片引用"), systemImage: "link.badge.plus")
                                }
                                .disabled(board.items.isEmpty || isExportingBoard)
                                Button {
                                    checkBoard(board, purpose: .png)
                                } label: {
                                    Label(TroveL10n.t("moodboard.export.png", fallback: "导出高清 PNG (2×)…"), systemImage: "photo")
                                }
                                Button {
                                    checkBoard(board, purpose: .pdf)
                                } label: {
                                    Label(TroveL10n.t("moodboard.export.pdf", fallback: "导出 PDF 画板…"), systemImage: "doc.richtext")
                                }
                            } label: {
                                Group {
                                    if isExportingBoard {
                                        ProgressView().controlSize(.mini).frame(width: 24, height: 24)
                                    } else {
                                        Image(systemName: "square.and.arrow.up")
                                            .font(.caption.weight(.semibold))
                                            .frame(width: 24, height: 24)
                                    }
                                }
                            }
                            .menuStyle(.borderlessButton)
                            .menuIndicator(.hidden)
                            .fixedSize()
                            .disabled(board.items.isEmpty || isExportingBoard)
                            .help(TroveL10n.t("moodboard.export.help", fallback: "后台导出当前情绪板为高清 Display P3 PNG 或 PDF"))
                            .accessibilityLabel(TroveL10n.t("moodboard.export.a11y", fallback: "导出情绪板"))

                            // Floating Pin Button
                            Button {
                                appState.toggleFloatingMoodboard(boardId: board.id)
                            } label: {
                                Image(systemName: "pin")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 24, height: 24)
                            }
                            .buttonStyle(.plain)
                            .help(TroveL10n.t("moodboard.s2.toolbar.floating_pin_help", fallback: "在无边框置顶参考板中打开当前画板 (⌥⌘P)"))
                            .accessibilityLabel(TroveL10n.t("moodboard.s2.toolbar.floating_pin_a11y", fallback: "打开悬浮置顶参考板"))
                        } else {
                            // Compact Overflow Menu for 980×640 / narrow panes (zero clipping at either edge!)
                            Divider().frame(height: 14)

                            Menu {
                                if isNarrow {
                                    Button {
                                        isMarqueeMode.toggle()
                                    } label: {
                                        Label(
                                            TroveL10n.t("moodboard.s2.marquee.a11y", fallback: "切换框选多选模式"),
                                            systemImage: isMarqueeMode ? "checkmark.circle.fill" : "cursorarrow.and.square.on.square.dashed"
                                        )
                                    }
                                    if isUltraCompact {
                                        Button {
                                            if useMetal {
                                                sendMetalCameraCommand(.fitAll(topInset: 64.0, padding: 36.0, animated: true))
                                            } else {
                                                fitSwiftUIFallbackBoard(board: board)
                                            }
                                        } label: {
                                            Label(
                                                TroveL10n.t("moodboard.s2.zoom.reset_help", fallback: "适配全部节点到视口 (⌘0)"),
                                                systemImage: "viewfinder"
                                            )
                                        }
                                        .disabled(board.items.isEmpty)
                                    }
                                    Divider()
                                }
                                Button {
                                    arrangeByColorTone(board: board)
                                } label: {
                                    Label(TroveL10n.t("moodboard.s2.toolbar.arrange_color", fallback: "按色调"), systemImage: "paintpalette")
                                }
                                .disabled(board.items.isEmpty || !appState.isWritable)
                                Button {
                                    startSemanticPreview = true
                                    showReferences = true
                                } label: {
                                    Label(TroveL10n.t("moodboard.v095.toolbar.semantic_cluster", fallback: "语义聚簇"), systemImage: "sparkles.rectangle.stack")
                                }
                                .disabled(board.items.count < 2 || !appState.isWritable || isSemanticWorkbenchBusy)
                                Button {
                                    findSimilarFromBoardCentroid(board: board, selectedOnly: false)
                                } label: {
                                    Label(TroveL10n.t("moodboard.v095.toolbar.centroid_search", fallback: "质心反查"), systemImage: "sparkle.magnifyingglass")
                                }
                                .disabled(board.items.isEmpty || isSemanticWorkbenchBusy)
                                Button {
                                    runAnchorConstrainedProjection(board: board)
                                } label: {
                                    Label(TroveL10n.t("atlas.toolbar.anchor_project", fallback: "锚点投影"), systemImage: "point.3.filled.connected.trianglepath.dotted")
                                }
                                .disabled(board.items.count < 2 || !appState.isWritable || atlasStore.isProjecting)
                                Divider()
                                Button {
                                    showDimFilterBar.toggle()
                                    if !showDimFilterBar && dimFilterDraft.isEmpty {
                                        atlasStore.clearDimFilter()
                                    }
                                } label: {
                                    Label(TroveL10n.t("atlas.toolbar.dim_filter_a11y", fallback: "展开保位过滤栏"), systemImage: "line.3.horizontal.decrease.circle")
                                }
                                Button {
                                    showLandmarksPopover = true
                                } label: {
                                    Label(TroveL10n.t("atlas.toolbar.landmarks_a11y", fallback: "管理视口空间地标"), systemImage: lmCount > 0 ? "bookmark.fill" : "bookmark")
                                }
                                Divider()
                                Button {
                                    checkBoard(board, purpose: .check)
                                } label: {
                                    Label(TroveL10n.t("delivery.board.check", fallback: "检查图片引用"), systemImage: "link.badge.plus")
                                }
                                .disabled(board.items.isEmpty || isExportingBoard)
                                Button {
                                    checkBoard(board, purpose: .png)
                                } label: {
                                    Label(TroveL10n.t("moodboard.export.png", fallback: "导出高清 PNG (2×)…"), systemImage: "photo")
                                }
                                .disabled(board.items.isEmpty || isExportingBoard)
                                Button {
                                    checkBoard(board, purpose: .pdf)
                                } label: {
                                    Label(TroveL10n.t("moodboard.export.pdf", fallback: "导出 PDF 画板…"), systemImage: "doc.richtext")
                                }
                                .disabled(board.items.isEmpty || isExportingBoard)
                                Divider()
                                Button {
                                    appState.toggleFloatingMoodboard(boardId: board.id)
                                } label: {
                                    Label(TroveL10n.t("moodboard.s2.toolbar.floating_pin", fallback: "悬浮置顶"), systemImage: "pin")
                                }
                            } label: {
                                Image(systemName: "ellipsis.circle")
                                    .font(.caption.weight(.semibold))
                                    .frame(width: 24, height: 24)
                            }
                            .menuStyle(.borderlessButton)
                            .menuIndicator(.hidden)
                            .fixedSize()
                            .popover(isPresented: $showLandmarksPopover, arrowEdge: .bottom) {
                                landmarksPopoverView(board: board)
                            }
                            .help(TroveL10n.t("toolbar.more.help", fallback: "更多操作"))
                            .accessibilityLabel(TroveL10n.t("toolbar.more.help", fallback: "更多操作"))
                        }
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
                    .frame(height: 32)
                    .troveGlassCapsule(interactive: true)

                    // 3. Zoom & Fit Pill (Leaf-Isolated Readout -> Zero 120 Hz Parent Rebuilds)
                    HStack(spacing: isNarrow ? 1 : 2) {
                        Button {
                            if useMetal {
                                sendMetalCameraCommand(.zoomBy(1.0 / 1.25))
                            } else {
                                zoomCanvasAroundViewportCenter(to: canvasScale / 1.25, animated: true)
                            }
                        } label: {
                            Image(systemName: isNarrow ? "minus" : "minus.magnifyingglass")
                                .font(.caption.weight(isNarrow ? .semibold : .regular))
                                .frame(width: isNarrow ? 20 : 24, height: 24)
                        }
                        .buttonStyle(.plain)
                        .help(TroveL10n.t("moodboard.s2.zoom.out", fallback: "缩小画布"))
                        .accessibilityLabel(TroveL10n.t("moodboard.s2.zoom.out", fallback: "缩小画布"))

                        AtlasZoomPercentButton(store: zoomReadoutStore, compact: isNarrow) {
                            if useMetal {
                                sendMetalCameraCommand(.reset100)
                            } else {
                                troveWithAnimation(enabled: appState.displayOptions.enableAnimations, reduceMotion: reduceMotion, .spring(duration: 0.22)) {
                                    canvasScale = 1.0
                                    scaleBase = 1.0
                                    settledCanvasScale = 1.0
                                    canvasOffset = .zero
                                    dragStartOffset = .zero
                                    zoomReadoutStore.zoomPercent = 100
                                }
                            }
                        }

                        Button {
                            if useMetal {
                                sendMetalCameraCommand(.zoomBy(1.25))
                            } else {
                                zoomCanvasAroundViewportCenter(to: canvasScale * 1.25, animated: true)
                            }
                        } label: {
                            Image(systemName: isNarrow ? "plus" : "plus.magnifyingglass")
                                .font(.caption.weight(isNarrow ? .semibold : .regular))
                                .frame(width: isNarrow ? 20 : 24, height: 24)
                        }
                        .buttonStyle(.plain)
                        .help(TroveL10n.t("moodboard.s2.zoom.in", fallback: "放大画布"))
                        .accessibilityLabel(TroveL10n.t("moodboard.s2.zoom.in", fallback: "放大画布"))

                        if !isUltraCompact {
                            Divider().frame(height: 14)

                            Button {
                                if useMetal {
                                    sendMetalCameraCommand(.fitAll(topInset: 64.0, padding: 36.0, animated: true))
                                } else {
                                    fitSwiftUIFallbackBoard(board: board)
                                }
                            } label: {
                                Image(systemName: "viewfinder")
                                    .font(.caption)
                                    .frame(width: isNarrow ? 20 : 24, height: 24)
                            }
                            .buttonStyle(.plain)
                            .disabled(board.items.isEmpty)
                            .help(TroveL10n.t("moodboard.s2.zoom.reset_help", fallback: "适配全部节点到视口 (⌘0)"))
                            .accessibilityLabel(TroveL10n.t("moodboard.s2.zoom.reset_help", fallback: "适配全部节点到视口"))
                        }
                    }
                    .padding(.horizontal, isNarrow ? 5 : 6)
                    .padding(.vertical, 4)
                    .frame(height: 32)
                    .troveGlassCapsule(interactive: true)
                }
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func fitSwiftUIFallbackBoard(board: MoodboardDoc) {
        guard !board.items.isEmpty, viewportSize.width >= 40, viewportSize.height >= 40 else { return }
        let minX = board.items.map(\.x).min() ?? 0
        let minY = board.items.map(\.y).min() ?? 0
        let maxX = board.items.map { $0.x + max(40.0, $0.w) }.max() ?? 400
        let maxY = board.items.map { $0.y + max(40.0, $0.h) }.max() ?? 300
        let safeTop: CGFloat = 64
        let pad: CGFloat = 36
        let availW = max(80, viewportSize.width - pad * 2)
        let availH = max(80, viewportSize.height - safeTop - pad * 2)
        let targetScale = CGFloat(max(0.25, min(1.0, min(Double(availW) / max(120, maxX - minX), Double(availH) / max(120, maxY - minY)))))
        let midX = (minX + maxX) * 0.5
        let midY = (minY + maxY) * 0.5
        let off = CGSize(
            width: viewportSize.width * 0.5 - CGFloat(midX) * targetScale,
            height: safeTop + (viewportSize.height - safeTop) * 0.5 - CGFloat(midY) * targetScale
        )
        troveWithAnimation(enabled: appState.displayOptions.enableAnimations, reduceMotion: reduceMotion, .spring(duration: 0.25)) {
            canvasScale = targetScale
            scaleBase = targetScale
            settledCanvasScale = targetScale
            canvasOffset = off
            dragStartOffset = off
            zoomReadoutStore.zoomPercent = Int((targetScale * 100).rounded())
        }
    }

    // MARK: - Selection HUD Bar

    private var precisionButton: some View {
        Button {
            showPrecision.toggle()
        } label: {
            Label(TroveL10n.t("delivery.board.layout", fallback: "精确布局"), systemImage: "slider.horizontal.3")
                .font(.caption.weight(.medium)).padding(.horizontal, 4).frame(minHeight: 26)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(TroveL10n.t("delivery.board.instructions", fallback: "方向键微调 1 点，按住 ⇧ 移动 10 点。"))
        .popover(isPresented: $showPrecision) {
            MoodboardLayoutInspector(
                board: activeBoard, selected: selectedNodes, writable: appState.isWritable,
                edit: { field, value in
                    guard let node = selectedNodes.first, appState.guardWritableForLibraryMutation(),
                          let updated = MoodboardLayout.set(field, value: value, on: node.id, in: activeBoard) else { return false }
                    return updated == activeBoard || saveBoardEdit(updated, label: field.label)
                },
                action: { applyNodeAction($0, to: Array(selectedNodeIds), in: activeBoard) },
                align: { alignSelectedNodes(in: activeBoard, mode: $0) },
                makeList: { name in
                    let ids = selectedNodes.compactMap { node -> String? in
                        guard !node.itemId.isEmpty, let idx = appState.itemIndex(forItemId: node.itemId),
                              !appState.isItemHiddenInLockedVault(itemIdx: idx) else { return nil }
                        return node.itemId
                    }
                    guard let list = appState.workbench.addList(name: name, ids: ids) else {
                        appState.showToast(TroveL10n.t("delivery.board.nothing", fallback: "请选中至少一张有效的素材卡片。"), severity: .warning)
                        return
                    }
                    showPrecision = false
                    appState.showToast(TroveL10n.f("delivery.board.created", fallback: "已创建「%@」，含 %d 项", list.name, list.assets.ids.count), severity: .success)
                }
            )
        }
    }

    private func selectionHudBar(board: MoodboardDoc) -> some View {
        let sel = selectedNodes
        let selIds = Array(selectedNodeIds)
        let allLocked = sel.allSatisfy(\.locked)
        let allAspectLocked = sel.allSatisfy(\.aspectLocked)

        return HStack(spacing: 6) {
            Text(TroveL10n.f("moodboard.s2.hud.selected_count", fallback: "已选 %lld 项", sel.count))
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 6)

            Divider().frame(height: 14)

            precisionButton
            Button { showReferences = true } label: {
                Image(systemName: "rectangle.3.group").frame(width: 24, height: 24)
            }
            .buttonStyle(.plain).help(ReferenceText.t("panel"))
            .accessibilityLabel(ReferenceText.t("panel"))
            Button {
                applyNodeAction(.rotate(-15), to: selIds, in: board)
            } label: {
                Image(systemName: "rotate.left")
                    .font(.caption)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(TroveL10n.t("moodboard.s2.action.rotate_left", fallback: "左旋 15°"))
            .accessibilityLabel(TroveL10n.t("moodboard.s2.action.rotate_left_a11y", fallback: "左旋 15 度"))

            Button {
                applyNodeAction(.rotate(15), to: selIds, in: board)
            } label: {
                Image(systemName: "rotate.right")
                    .font(.caption)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(TroveL10n.t("moodboard.s2.action.rotate_right", fallback: "右旋 15°"))
            .accessibilityLabel(TroveL10n.t("moodboard.s2.action.rotate_right_a11y", fallback: "右旋 15 度"))

            if sel.contains(where: { abs($0.rotation) > 0.1 }) {
                Button {
                    applyNodeAction(.resetRotation, to: selIds, in: board)
                } label: {
                    Text("0°")
                        .font(.caption2.monospacedDigit())
                        .padding(.horizontal, 6)
                        .frame(minWidth: 24, minHeight: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(TroveL10n.t("moodboard.s2.action.reset_rotation_help", fallback: "归零旋转角度"))
            }

            Divider().frame(height: 14)

            Button {
                applyNodeAction(.toggleAspectLock, to: selIds, in: board)
            } label: {
                Image(systemName: allAspectLocked ? "aspectratio.fill" : "aspectratio")
                    .font(.caption)
                    .foregroundStyle(allAspectLocked ? Color.accentColor : Color.secondary)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(
                allAspectLocked
                    ? TroveL10n.t("moodboard.s2.hud.aspect_lock_on", fallback: "缩放等比锁定：开")
                    : TroveL10n.t("moodboard.s2.hud.aspect_lock_off", fallback: "缩放等比锁定：关（自由拉伸）")
            )
            .accessibilityLabel(TroveL10n.t("moodboard.s2.hud.aspect_lock_a11y", fallback: "切换等比缩放锁定"))

            Button {
                applyNodeAction(.toggleLock, to: selIds, in: board)
            } label: {
                Image(systemName: allLocked ? "lock.fill" : "lock.open")
                    .font(.caption)
                    .foregroundStyle(allLocked ? Color.orange : Color.secondary)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(
                allLocked
                    ? TroveL10n.t("delivery.board.unlock", fallback: "解除完全锁定")
                    : TroveL10n.t("delivery.board.lock", fallback: "完全锁定")
            )
            .accessibilityLabel(
                allLocked
                    ? TroveL10n.t("moodboard.s2.hud.unlock_node", fallback: "解锁节点")
                    : TroveL10n.t("moodboard.s2.hud.lock_node", fallback: "锁定节点")
            )

            Button {
                applyNodeAction(.bringToFront, to: selIds, in: board)
            } label: {
                Image(systemName: "square.3.layers.3d.top.filled")
                    .font(.caption)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(TroveL10n.t("moodboard.s2.action.bring_front", fallback: "置于顶层"))
            .accessibilityLabel(TroveL10n.t("moodboard.s2.action.bring_front", fallback: "置于顶层"))

            Button {
                applyNodeAction(.sendToBack, to: selIds, in: board)
            } label: {
                Image(systemName: "square.3.layers.3d.bottom.filled")
                    .font(.caption)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(TroveL10n.t("moodboard.s2.action.send_back", fallback: "置于底层"))
            .accessibilityLabel(TroveL10n.t("moodboard.s2.action.send_back", fallback: "置于底层"))

            if sel.count == 2 {
                let firstId = sel[0].id
                let secondId = sel[1].id
                let isConnected = connectorStore.hasConnector(between: firstId, and: secondId, boardId: board.id, libKey: currentLibKey)
                Divider().frame(height: 14)

                Button {
                    toggleConnectorBetweenSelected(board: board, fromId: firstId, toId: secondId)
                } label: {
                    Label(
                        isConnected
                            ? TroveL10n.t("moodboard.connector.disconnect", fallback: "断开连线")
                            : TroveL10n.t("moodboard.connector.connect", fallback: "连线"),
                        systemImage: isConnected ? "link.badge.minus" : "arrow.triangle.branch"
                    )
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(isConnected ? Color.orange : Color.cyan)
                    .padding(.horizontal, 6)
                    .frame(height: 22)
                }
                .buttonStyle(.plain)
                .help(isConnected
                    ? TroveL10n.t("moodboard.connector.disconnect_help", fallback: "断开这两个节点之间的连线")
                    : TroveL10n.t("moodboard.connector.connect_help", fallback: "在所选两个节点间建立带箭头连线"))
            }

            if sel.count >= 2 {
                Menu {
                    ForEach(MoodboardLayout.Alignment.allCases, id: \.self) { mode in
                        Button { alignSelectedNodes(in: board, mode: mode) } label: {
                            Label(mode.label, systemImage: mode.icon)
                        }
                        .disabled(!appState.isWritable || sel.filter { mode.accepts($0) }.count < mode.minimum)
                    }
                } label: {
                    Image(systemName: "align.horizontal.left").frame(width: 26, height: 26)
                }
                .menuStyle(.borderlessButton).fixedSize().help(TroveL10n.t("delivery.board.align", fallback: "对齐与分布")).accessibilityLabel(TroveL10n.t("delivery.board.align", fallback: "对齐与分布"))
            }

            if sel.contains(where: { !$0.itemId.isEmpty && ($0.kind == .image || $0.kind == .pageExcerpt) }) {
                let visualSelIds = Set(sel.filter { $0.kind == .image || $0.kind == .pageExcerpt }.map(\.id))
                let boardAnchors = atlasStore.anchors(forBoardId: board.id)
                let allAnchored = !visualSelIds.isEmpty && visualSelIds.allSatisfy { boardAnchors.contains($0) }
                Divider().frame(height: 14)

                Button {
                    let locked = atlasStore.toggleAnchors(
                        nodeIds: visualSelIds,
                        boardId: board.id,
                        lib: appState.libHandle,
                        libKey: currentLibKey
                    )
                    appState.showToast(
                        locked
                            ? TroveL10n.f("atlas.toast.anchors_locked", fallback: "已将 %d 个节点锁定为空间锚点", visualSelIds.count)
                            : TroveL10n.f("atlas.toast.anchors_unlocked", fallback: "已解除 %d 个节点的空间锚点", visualSelIds.count)
                    )
                } label: {
                    Label(
                        allAnchored
                            ? TroveL10n.t("atlas.hud.unlock_anchor", fallback: "解除锚点")
                            : TroveL10n.t("atlas.hud.lock_anchor", fallback: "设为锚点"),
                        systemImage: allAnchored ? "pin.slash.fill" : "pin.fill"
                    )
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(allAnchored ? Color.orange : Color.primary)
                    .padding(.horizontal, 6)
                    .frame(minHeight: 24)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(TroveL10n.t("atlas.hud.anchor_help", fallback: "锚点节点在执行相似投影时将保持原坐标不动"))
                .accessibilityLabel(TroveL10n.t("atlas.hud.lock_anchor", fallback: "设为锚点"))

                Button {
                    findSimilarFromBoardCentroid(board: board, selectedOnly: true)
                } label: {
                    Label(TroveL10n.t("moodboard.v095.hud.centroid_similar", fallback: "选区反查同类"), systemImage: "sparkle.magnifyingglass")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 6)
                        .frame(minHeight: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isSemanticWorkbenchBusy)
                .help(TroveL10n.t("moodboard.v095.hud.centroid_similar_help", fallback: "以当前框选素材的视觉质心反查全库同类素材"))
                .accessibilityLabel(TroveL10n.t("moodboard.v095.hud.centroid_similar_a11y", fallback: "以框选区质心反查全库同类"))
            }

            if let selectedFrame = sel.first(where: { $0.kind == .frame }) {
                Divider().frame(height: 14)

                Menu {
                    ForEach(AtlasCrystallizeTarget.allCases) { target in
                        Button {
                            _ = atlasStore.crystallizeFrame(selectedFrame, in: board, as: target, appState: appState)
                        } label: {
                            Label(target.title, systemImage: target.systemImage)
                        }
                    }
                } label: {
                    Label(TroveL10n.t("atlas.hud.crystallize", fallback: "一键结晶"), systemImage: "sparkles")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Color.purple)
                        .padding(.horizontal, 6)
                        .frame(minHeight: 24)
                        .contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help(TroveL10n.t("atlas.hud.crystallize_help", fallback: "将分组框内素材一键结晶为标签、虚拟合集或视觉配方"))
                .accessibilityLabel(TroveL10n.t("atlas.hud.crystallize", fallback: "一键结晶"))
            }

            Divider().frame(height: 14)

            Button(role: .destructive) {
                applyNodeAction(.remove, to: selIds, in: board)
            } label: {
                Image(systemName: "trash")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(TroveL10n.t("moodboard.s2.hud.remove_help", fallback: "从画板移除选中项 (⌫)"))
            .accessibilityLabel(TroveL10n.t("moodboard.s2.hud.remove_a11y", fallback: "从画板移除选中元素"))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .troveGlassCapsule(interactive: true)
        .shadow(color: .black.opacity(0.18), radius: 12, y: 4)
    }

    // MARK: - Empty State

    private func emptyBoardView(board: MoodboardDoc, size: CGSize) -> some View {
        let candidateCount = appState.moodboardCandidateSelectionCount
        return TroveEmptyStateView {
            Label(TroveL10n.t("moodboard.s2.empty.title", fallback: "情绪板暂无素材"), systemImage: "rectangle.3.group")
        } description: {
            Text(TroveL10n.t("moodboard.s2.empty.desc", fallback: "拖入 Finder 文件、按 ⌘V 粘贴已复制素材、插入便签与分组框，或在图库选中后点按「添加已选」。"))
        } actions: {
            HStack(spacing: 10) {
                Button {
                    addSelection(to: board)
                } label: {
                    Label(
                        candidateCount > 0
                            ? TroveL10n.f("moodboard.s2.empty.add_selected_n", fallback: "添加已选素材 (%lld)", candidateCount)
                            : TroveL10n.t("moodboard.s2.empty.add_selected", fallback: "添加已选素材"),
                        systemImage: "plus.rectangle.on.rectangle"
                    )
                }
                .buttonStyle(.borderedProminent)
                .disabled(!appState.canAddSelectionToMoodboard || !appState.isWritable)
                .help(appState.isWritable ? TroveL10n.t("moodboard.s2.empty.add_selected_help", fallback: "将图库中已选素材添加到情绪板") : appState.readOnlyReasonMessage)

                Button {
                    addNoteNode(to: board)
                } label: {
                    Label(TroveL10n.t("moodboard.s2.btn.new_note", fallback: "新建便签"), systemImage: "note.text")
                }
                .buttonStyle(.bordered)
                .disabled(!appState.isWritable)
                .help(appState.isWritable ? TroveL10n.t("moodboard.s2.btn.new_note", fallback: "新建便签") : appState.readOnlyReasonMessage)

                Button {
                    appState.toggleFloatingMoodboard(boardId: board.id)
                } label: {
                    Label(TroveL10n.t("moodboard.s2.btn.floating_board", fallback: "悬浮参考板"), systemImage: "pin")
                }
                .buttonStyle(.bordered)
                .help(TroveL10n.t("moodboard.s2.btn.floating_board_help", fallback: "在置顶透明参考板中打开 (⌥⌘P)"))
            }
        }
        .frame(width: size.width, height: size.height)
    }

    // MARK: - Note / Frame Editor Sheet

    private func nodeTextEditorSheet(board: MoodboardDoc) -> some View {
        let palette: [(String, String)] = [
            ("#FEF08A", TroveL10n.t("moodboard.s2.color.warm_yellow", fallback: "暖黄")),
            ("#BBF7D0", TroveL10n.t("moodboard.s2.color.mint", fallback: "薄荷")),
            ("#BAE6FD", TroveL10n.t("moodboard.s2.color.sky_blue", fallback: "天蓝")),
            ("#E9D5FF", TroveL10n.t("moodboard.s2.color.lavender", fallback: "淡紫")),
            ("#FECDD3", TroveL10n.t("moodboard.s2.color.sakura_pink", fallback: "樱粉")),
            ("#E5E7EB", TroveL10n.t("moodboard.s2.color.light_gray", fallback: "浅灰")),
        ]
        return VStack(alignment: .leading, spacing: 14) {
            Text(TroveL10n.t("moodboard.s2.editor.title", fallback: "编辑节点内容"))
                .font(.headline)

            TextField(TroveL10n.t("moodboard.s2.editor.title_ph", fallback: "标题（可选）"), text: $editTitleDraft)
                .textFieldStyle(.roundedBorder)

            TextEditor(text: $editNoteDraft)
                .font(.body)
                .frame(height: 110)
                .padding(4)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.7))

            HStack(spacing: 8) {
                Text(TroveL10n.t("moodboard.s2.editor.swatch_label", fallback: "色卡"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                ForEach(palette, id: \.0) { hex, label in
                    Button {
                        editColorHexDraft = hex
                    } label: {
                        Circle()
                            .fill(Self.colorFromHex(hex))
                            .frame(width: 20, height: 20)
                            .overlay(
                                Circle()
                                    .strokeBorder(
                                        editColorHexDraft.uppercased() == hex ? Color.accentColor : Color.primary.opacity(0.25),
                                        lineWidth: editColorHexDraft.uppercased() == hex ? 2.2 : 0.8
                                    )
                            )
                            .frame(width: 24, height: 24)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .help(label)
                }
            }

            HStack {
                Spacer()
                Button(TroveL10n.t("moodboard.s2.btn.cancel", fallback: "取消")) { editingNodeId = nil }
                Button(TroveL10n.t("moodboard.s2.btn.save", fallback: "保存")) {
                    guard appState.guardWritableForLibraryMutation() else {
                        editingNodeId = nil
                        return
                    }
                    guard let nid = editingNodeId else { return }
                    var updated = board
                    if let idx = updated.items.firstIndex(where: { $0.id == nid && !$0.locked }) {
                        updated.items[idx].title = editTitleDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                        updated.items[idx].note = editNoteDraft
                        updated.items[idx].colorHex = editColorHexDraft
                        saveBoardEdit(updated, label: TroveL10n.t("moodboard.s2.editor.title", fallback: "编辑节点内容"))
                    }
                    editingNodeId = nil
                }
                .buttonStyle(.borderedProminent)
                .disabled(!appState.isWritable)
            }
        }
        .padding(20)
        .frame(width: 380)
    }

    // MARK: - Local Undo & Viewport Zoom Helpers

    private func addSelection(to board: MoodboardDoc) {
        guard appState.guardWritableForLibraryMutation() else { return }
        pushUndoSnapshot(label: TroveL10n.t("moodboard.s2.undo.add_assets", fallback: "添加素材到画板"))
        _ = appState.addSelectedToMoodboard(boardId: board.id)
    }

    private func undoEntry(label: String) -> MoodboardUndoEntry {
        MoodboardUndoEntry(
            boards: appState.extendedMeta.doc.moodboards,
            activeBoardId: appState.activeMoodboardId,
            connectorsByBoard: connectorStore.snapshot(forLibKey: currentLibKey),
            label: label
        )
    }

    @discardableResult
    func saveBoardEdit(_ board: MoodboardDoc, label: String) -> Bool {
        let entry = undoEntry(label: label)
        guard appState.extendedMeta.upsertMoodboard(board) else {
            appState.showToast(TroveL10n.t("delivery.board.fail", fallback: "无法保存画板，请核对权限和文件状态"), severity: .error)
            return false
        }
        recordUndo(entry)
        return true
    }

    /// Capture the old board, but leave redo and undo intact for a failed or duplicate drop.
    func placeAssets(_ ids: [String], on boardId: String, label: String) {
        guard !ids.isEmpty, !appState.privacyVault.isPrivacyShieldActive else { return }
        guard !appState.containsLockedItems(ids) else {
            appState.showLockedVaultBlockedToast()
            return
        }
        let entry = undoEntry(label: label)
        let target = boardId == "default" && appState.extendedMeta.doc.moodboards.isEmpty ? nil : boardId
        if appState.addItemIdsToMoodboard(ids, boardId: target) > 0 { recordUndo(entry) }
    }

    func pushUndoSnapshot(label: String) {
        recordUndo(undoEntry(label: label))
    }

    private func recordUndo(_ entry: MoodboardUndoEntry) {
        undoStack.append(entry)
        redoStack.removeAll()
        if undoStack.count > 40 {
            undoStack.removeFirst(undoStack.count - 40)
        }
    }

    private func applySnapshot(_ snap: MoodboardUndoEntry) {
        let currentIds = Set(appState.extendedMeta.doc.moodboards.map(\.id))
        let targetIds = Set(snap.boards.map(\.id))
        for b in snap.boards {
            _ = appState.extendedMeta.upsertMoodboard(b)
        }
        for obsoleteId in currentIds.subtracting(targetIds) {
            _ = appState.extendedMeta.deleteMoodboard(id: obsoleteId)
        }
        connectorStore.restoreSnapshot(snap.connectorsByBoard, forLibKey: currentLibKey)
        atlasStore.restoreEdgesSnapshot(snap.connectorsByBoard, lib: appState.libHandle, libKey: currentLibKey)
        let nextActiveId = snap.activeBoardId ?? snap.boards.first?.id
        appState.activeMoodboardId = nextActiveId
        if let fId = FloatingMoodboardController.shared.selectedBoardId, !targetIds.contains(fId) {
            FloatingMoodboardController.shared.selectedBoardId = nextActiveId
        }
        let survivingNodeIds = Set(activeBoard.items.map(\.id))
        selectedNodeIds = selectedNodeIds.intersection(survivingNodeIds)
    }

    private func performLocalUndo() {
        guard appState.guardWritableForLibraryMutation() else { return }
        guard let snap = undoStack.popLast() else { return }
        let redoEntry = MoodboardUndoEntry(
            boards: appState.extendedMeta.doc.moodboards,
            activeBoardId: appState.activeMoodboardId,
            connectorsByBoard: connectorStore.snapshot(forLibKey: currentLibKey),
            label: snap.label
        )
        redoStack.append(redoEntry)
        if redoStack.count > 40 {
            redoStack.removeFirst(redoStack.count - 40)
        }
        applySnapshot(snap)
        appState.showToast(TroveL10n.f("moodboard.toast.undone", fallback: "已撤销：%@", snap.label))
    }

    private func performLocalRedo() {
        guard appState.guardWritableForLibraryMutation() else { return }
        guard let snap = redoStack.popLast() else { return }
        let undoEntry = MoodboardUndoEntry(
            boards: appState.extendedMeta.doc.moodboards,
            activeBoardId: appState.activeMoodboardId,
            connectorsByBoard: connectorStore.snapshot(forLibKey: currentLibKey),
            label: snap.label
        )
        undoStack.append(undoEntry)
        if undoStack.count > 40 {
            undoStack.removeFirst(undoStack.count - 40)
        }
        applySnapshot(snap)
        appState.showToast(TroveL10n.f("moodboard.toast.redone", fallback: "已重做：%@", snap.label))
    }

    private func toggleConnectorBetweenSelected(board: MoodboardDoc, fromId: String, toId: String) {
        guard appState.guardWritableForLibraryMutation() else { return }
        let already = atlasStore.hasEdge(between: fromId, and: toId, boardId: board.id)
            || connectorStore.hasConnector(between: fromId, and: toId, boardId: board.id, libKey: currentLibKey)
        pushUndoSnapshot(label: already
            ? TroveL10n.t("moodboard.connector.disconnect", fallback: "断开连线")
            : TroveL10n.t("moodboard.connector.connect", fallback: "连线"))
        let created = atlasStore.toggleEdge(
            from: fromId,
            to: toId,
            boardId: board.id,
            lib: appState.libHandle,
            libKey: currentLibKey
        )
        appState.showToast(created
            ? TroveL10n.t("moodboard.toast.connected", fallback: "已建立节点连线")
            : TroveL10n.t("moodboard.toast.disconnected", fallback: "已断开节点连线"))
    }

    private func refreshBoardCache(for key: BoardCacheKey, board: MoodboardDoc) {
        let sorted = MoodboardNodeCacheBuilder.canvasNodes(for: board, appState: appState)
        let libKey = "\(key.libraryPath ?? "")|\(key.layoutRevision)|\(key.libRev)|\(key.vaultStateRevision)"
        let existing = (libKey == cachedPathsLibKey) ? cachedImagePaths : [:]
        selectedNodeIds.formIntersection(Set(sorted.map(\.id)))
        cachedSortedNodes = sorted
        cachedImagePaths = MoodboardNodeCacheBuilder.resolveImagePaths(
            for: sorted,
            appState: appState,
            reusing: existing
        )
        cachedPathsLibKey = libKey
        cachedBoardKey = key
    }

    private func zoomCanvasAroundViewportCenter(to targetScale: CGFloat, animated: Bool) {
        let clamped = min(3.0, max(0.25, targetScale))
        let oldScale = max(0.25, canvasScale)
        let ratio = clamped / oldScale
        let vx = viewportSize.width * 0.5
        let vy = viewportSize.height * 0.5
        let nextOffset = CGSize(
            width: vx - (vx - canvasOffset.width) * ratio,
            height: vy - (vy - canvasOffset.height) * ratio
        )
        let apply = {
            canvasScale = clamped
            scaleBase = clamped
            settledCanvasScale = clamped
            canvasOffset = nextOffset
            dragStartOffset = nextOffset
            zoomReadoutStore.zoomPercent = Int((clamped * 100.0).rounded())
        }
        if animated {
            troveWithAnimation(enabled: appState.displayOptions.enableAnimations, reduceMotion: reduceMotion, .easeOut(duration: 0.15)) {
                apply()
            }
        } else {
            apply()
        }
    }

    // MARK: - Board CRUD & Extra Node Creation

    private func duplicateBoard(_ board: MoodboardDoc) {
        guard appState.guardWritableForLibraryMutation() else { return }
        pushUndoSnapshot(label: TroveL10n.t("moodboard.undo.duplicate_board", fallback: "复制画板"))
        var idMap: [String: String] = [:]
        let copiedNodes = board.items.map { n -> MoodboardNode in
            var copy = n
            let newId = "n_\(UUID().uuidString.prefix(8))"
            idMap[n.id] = newId
            copy.id = newId
            return copy
        }
        let nb = MoodboardDoc(
            id: "mb_\(UUID().uuidString.prefix(8))",
            name: TroveL10n.f("moodboard.s2.board_copy_name", fallback: "%@ 副本", board.name),
            items: copiedNodes
        )
        _ = appState.extendedMeta.upsertMoodboard(nb)
        atlasStore.copyEdges(from: board.id, to: nb.id, idMap: idMap, lib: appState.libHandle, libKey: currentLibKey)
        connectorStore.copyConnectors(from: board.id, to: nb.id, idMap: idMap, libKey: currentLibKey)
        appState.activeMoodboardId = nb.id
        selectedNodeIds.removeAll()
        appState.showToast(TroveL10n.f("moodboard.toast.duplicated_board", fallback: "已复制情绪板「%@」", nb.name))
    }

    private func deleteCurrentBoard() {
        guard appState.guardWritableForLibraryMutation() else { return }
        let deleting = activeBoard
        pushUndoSnapshot(label: TroveL10n.f("moodboard.s2.undo.delete_board", fallback: "删除画板「%@」", deleting.name))
        _ = appState.extendedMeta.deleteMoodboard(id: deleting.id)
        selectedNodeIds.removeAll()
        let nextBoardId: String
        if let first = appState.extendedMeta.doc.moodboards.first {
            nextBoardId = first.id
        } else {
            let fresh = appState.extendedMeta.ensureDefaultMoodboard()
            nextBoardId = fresh.id
        }
        appState.activeMoodboardId = nextBoardId
        if FloatingMoodboardController.shared.selectedBoardId == deleting.id {
            FloatingMoodboardController.shared.selectedBoardId = nextBoardId
        }
        appState.showToast(TroveL10n.f("moodboard.s2.toast.deleted_board", fallback: "已删除情绪板「%@」", deleting.name))
    }

    func viewportCanvasCenter() -> CGPoint {
        let s = max(0.25, Double(canvasScale))
        return CGPoint(
            x: (Double(viewportSize.width) * 0.5 - Double(canvasOffset.width)) / s - 110.0,
            y: (Double(viewportSize.height) * 0.5 - Double(canvasOffset.height)) / s - 80.0
        )
    }

    private func addNoteNode(to board: MoodboardDoc, at worldPoint: CGPoint? = nil) {
        guard appState.guardWritableForLibraryMutation() else { return }
        pushUndoSnapshot(label: TroveL10n.t("moodboard.s2.btn.new_note", fallback: "新建便签"))
        var updated = board
        let anchor = worldPoint ?? viewportCanvasCenter()
        let maxZ = (updated.items.map(\.zIndex).max() ?? 0) + 1
        let jitter = worldPoint == nil ? Double((updated.items.count % 4) * 18) : 0.0
        let node = MoodboardNode(
            id: "n_\(UUID().uuidString.prefix(8))",
            itemId: "",
            x: Double(anchor.x) + jitter,
            y: Double(anchor.y) + jitter,
            w: 220,
            h: 160,
            zIndex: maxZ,
            note: TroveL10n.t("moodboard.s2.note.initial_body", fallback: "双击编辑灵感笔记…"),
            kind: .note,
            aspectLocked: false,
            colorHex: "#FEF08A",
            title: TroveL10n.t("moodboard.s2.note.initial_title", fallback: "灵感便签")
        )
        updated.items.append(node)
        _ = appState.extendedMeta.upsertMoodboard(updated)
        selectedNodeIds = [node.id]
        beginEditingNode(node)
    }

    private func addFrameNode(to board: MoodboardDoc, at worldPoint: CGPoint? = nil) {
        guard appState.guardWritableForLibraryMutation() else { return }
        pushUndoSnapshot(label: TroveL10n.t("moodboard.s2.undo.add_frame", fallback: "添加分组框"))
        var updated = board
        let anchor = worldPoint ?? viewportCanvasCenter()
        let minZ = (updated.items.map(\.zIndex).min() ?? 0) - 1
        let node = MoodboardNode(
            id: "n_\(UUID().uuidString.prefix(8))",
            itemId: "",
            x: Double(anchor.x) - (worldPoint == nil ? 40 : 0),
            y: Double(anchor.y) - (worldPoint == nil ? 30 : 0),
            w: 440,
            h: 320,
            zIndex: minZ,
            note: "",
            kind: .frame,
            aspectLocked: false,
            colorHex: "#BAE6FD",
            title: TroveL10n.t("moodboard.s2.frame.default_title", fallback: "分组区域")
        )
        updated.items.append(node)
        _ = appState.extendedMeta.upsertMoodboard(updated)
        selectedNodeIds = [node.id]
        appState.showToast(TroveL10n.t("moodboard.s2.toast.added_frame", fallback: "已添加分组框（双击标题可编辑）"))
    }

    func fitReferenceBoard(_ board: MoodboardDoc) {
        if isMetalAtlasActive(for: board) {
            sendMetalCameraCommand(.fitAll(topInset: 64, padding: 36, animated: true))
        } else {
            fitSwiftUIFallbackBoard(board: board)
        }
    }

    private func addDominantSwatchNode(to board: MoodboardDoc) {
        let ids = board.items.filter { $0.kind == .image || $0.kind == .pageExcerpt }.map(\.itemId)
        colorArrangeTask?.cancel()
        colorArrangeTask = Task { @MainActor in
            do {
                let colors = try await appState.boardColors(ids: ids)
                guard activeBoard == board else { return }
                guard !colors.palette.isEmpty else {
                    appState.showToast(ReferenceText.t("noColors"), severity: .info)
                    return
                }
                let updated = BoardReferenceArea.addingColors(colors.palette, title: board.name,
                    position: viewportCanvasCenter(), to: board)
                guard appState.guardWritableForLibraryMutation(),
                      saveBoardEdit(updated, label: ReferenceText.t("swatch")),
                      let id = updated.items.last?.id else { return }
                selectedNodeIds = [id]
            } catch is CancellationError { return }
            catch { appState.showToast(error.localizedDescription, severity: .error) }
        }
    }

    private func beginEditingNode(_ node: MoodboardNode) {
        guard !node.locked, appState.guardWritableForLibraryMutation() else { return }
        editingNodeId = node.id
        editTitleDraft = node.title
        editNoteDraft = node.note
        editColorHexDraft = node.colorHex.isEmpty ? "#FEF08A" : node.colorHex
    }

    // MARK: - Marquee, Snap Drag & Alignment

    private var currentMarqueeRect: CGRect? {
        guard let a = marqueeOrigin, let b = marqueeCurrent else { return nil }
        return CGRect(
            x: min(a.x, b.x),
            y: min(a.y, b.y),
            width: abs(b.x - a.x),
            height: abs(b.y - a.y)
        )
    }

    private func updateMarqueeSelection(board: MoodboardDoc) {
        guard let viewRect = currentMarqueeRect else { return }
        let s = max(0.25, Double(canvasScale))
        let canvasRect = CGRect(
            x: (Double(viewRect.minX) - Double(canvasOffset.width)) / s,
            y: (Double(viewRect.minY) - Double(canvasOffset.height)) / s,
            width: Double(viewRect.width) / s,
            height: Double(viewRect.height) / s
        )
        var hits: Set<String> = []
        for n in MoodboardNodeCacheBuilder.canvasNodes(for: board, appState: appState) where !n.locked {
            let nr = CGRect(x: n.x, y: n.y, width: n.w, height: n.h)
            if canvasRect.intersects(nr) {
                hits.insert(n.id)
            }
        }
        selectedNodeIds = hits
    }

    private func snappedDragResult(
        board: MoodboardDoc,
        leadNode: MoodboardNode,
        movingSet: Set<String>,
        rawDx: Double,
        rawDy: Double
    ) -> (dx: Double, dy: Double, guideX: Double?, guideY: Double?) {
        let others = board.items.filter { !movingSet.contains($0.id) }
        let snapTol = 6.0 / max(0.4, Double(canvasScale))

        var dx = rawDx
        var dy = rawDy
        var hitX: Double? = nil
        var hitY: Double? = nil

        let candX = leadNode.x + dx
        let candMidX = candX + leadNode.w * 0.5
        let candMaxX = candX + leadNode.w

        let candY = leadNode.y + dy
        let candMidY = candY + leadNode.h * 0.5
        let candMaxY = candY + leadNode.h

        var bestDxDist = snapTol
        var bestDyDist = snapTol

        for other in others {
            let oxs = [other.x, other.x + other.w * 0.5, other.x + other.w]
            let cxs = [candX, candMidX, candMaxX]
            for ox in oxs {
                for cx in cxs {
                    let d = abs(ox - cx)
                    if d < bestDxDist {
                        bestDxDist = d
                        dx = rawDx + (ox - cx)
                        hitX = ox
                    }
                }
            }

            let oys = [other.y, other.y + other.h * 0.5, other.y + other.h]
            let cys = [candY, candMidY, candMaxY]
            for oy in oys {
                for cy in cys {
                    let d = abs(oy - cy)
                    if d < bestDyDist {
                        bestDyDist = d
                        dy = rawDy + (oy - cy)
                        hitY = oy
                    }
                }
            }
        }

        return (dx, dy, hitX, hitY)
    }

    /// Expands any `.frame` ("分组框") in `baseSelection` to include all unlocked non-frame nodes
    /// whose centers lie inside that frame's bounding rectangle, giving true grouping behavior.
    func effectiveMovingNodeIds(board: MoodboardDoc, baseSelection: Set<String>) -> Set<String> {
        MoodboardLayout.movingIDs(baseSelection, nodes: MoodboardNodeCacheBuilder.canvasNodes(for: board, appState: appState))
    }

    private func handleNodeDragChanged(board: MoodboardDoc, leadNode: MoodboardNode, rawDx: Double, rawDy: Double) {
        guard appState.isWritable, leadNode.canMove else { return }
        let movingSet: Set<String>
        if activeDraggingNodeId == nil {
            activeDraggingNodeId = leadNode.id
            let base: Set<String>
            if !selectedNodeIds.contains(leadNode.id) {
                selectedNodeIds = [leadNode.id]
                base = [leadNode.id]
            } else {
                base = selectedNodeIds
            }
            movingSet = effectiveMovingNodeIds(board: board, baseSelection: base)
            activeDraggingMovingIds = movingSet
        } else {
            movingSet = activeDraggingMovingIds.isEmpty
                ? effectiveMovingNodeIds(board: board, baseSelection: selectedNodeIds.union([leadNode.id]))
                : activeDraggingMovingIds
        }

        let snapped = snappedDragResult(
            board: board,
            leadNode: leadNode,
            movingSet: movingSet,
            rawDx: rawDx,
            rawDy: rawDy
        )
        guideX = snapped.guideX
        guideY = snapped.guideY
        groupDragDelta = CGSize(width: snapped.dx, height: snapped.dy)
    }

    private func commitActiveDrag(board: MoodboardDoc, leadNode: MoodboardNode, rawDx: Double, rawDy: Double) {
        let wasDragging = (activeDraggingNodeId != nil)
        let leadId = activeDraggingNodeId ?? leadNode.id
        let cachedMoving = activeDraggingMovingIds
        activeDraggingNodeId = nil
        activeDraggingMovingIds = []
        groupDragDelta = .zero
        guideX = nil
        guideY = nil

        guard appState.isWritable, leadNode.canMove else { return }
        guard wasDragging || abs(rawDx) > 0.1 || abs(rawDy) > 0.1 else { return }

        let base: Set<String>
        if selectedNodeIds.contains(leadId) {
            base = selectedNodeIds
        } else {
            selectedNodeIds = [leadId]
            base = [leadId]
        }
        let moving = cachedMoving.isEmpty ? effectiveMovingNodeIds(board: board, baseSelection: base) : cachedMoving

        let snapped = snappedDragResult(
            board: board,
            leadNode: leadNode,
            movingSet: moving,
            rawDx: rawDx,
            rawDy: rawDy
        )
        let dx = snapped.dx
        let dy = snapped.dy

        guard abs(dx) > 0.1 || abs(dy) > 0.1 else { return }
        guard appState.guardWritableForLibraryMutation() else { return }
        var updated = board
        var maxZ = updated.items.map(\.zIndex).max() ?? 0
        for i in updated.items.indices {
            if moving.contains(updated.items[i].id) && updated.items[i].canMove {
                updated.items[i].x += dx
                updated.items[i].y += dy
                if updated.items[i].kind != .frame {
                    maxZ += 1
                    updated.items[i].zIndex = maxZ
                }
            }
        }
        saveBoardEdit(updated, label: TroveL10n.t("moodboard.undo.move", fallback: "移动节点"))
    }

    private func commitResize(board: MoodboardDoc, nodeId: String, newW: Double, newH: Double) {
        guard appState.guardWritableForLibraryMutation() else { return }
        var updated = board
        guard let idx = updated.items.firstIndex(where: { $0.id == nodeId }) else { return }
        guard !updated.items[idx].locked else { return }
        updated.items[idx].w = max(80, newW)
        updated.items[idx].h = max(60, newH)
        if updated != board { saveBoardEdit(updated, label: TroveL10n.t("delivery.board.resize", fallback: "调整卡片尺寸")) }
    }

    enum NodeAction {
        case rotate(Double)
        case resetRotation
        case toggleLock
        case togglePositionLock
        case toggleAspectLock
        case bringToFront
        case sendToBack
        case remove
    }

    private func applyNodeAction(_ action: NodeAction, to nodeIds: [String], in board: MoodboardDoc) {
        guard appState.guardWritableForLibraryMutation() else { return }
        var idSet = Set(nodeIds)
        if case .toggleLock = action {
            // Unlocking must include fully locked cards.
        } else {
            idSet.subtract(board.items.lazy.filter(\.locked).map(\.id))
        }
        guard !idSet.isEmpty else { return }
        let actionLabel: String = {
            switch action {
            case .rotate: return TroveL10n.t("moodboard.s2.undo.rotate", fallback: "旋转节点")
            case .resetRotation: return TroveL10n.t("moodboard.s2.undo.reset_rotation", fallback: "归零角度")
            case .toggleLock: return TroveL10n.t("moodboard.s2.undo.toggle_lock", fallback: "切换锁定")
            case .togglePositionLock: return TroveL10n.t("delivery.board.position", fallback: "锁定位置")
            case .toggleAspectLock: return TroveL10n.t("moodboard.s2.undo.toggle_aspect_lock", fallback: "切换等比锁定")
            case .bringToFront: return TroveL10n.t("moodboard.s2.action.bring_front", fallback: "置于顶层")
            case .sendToBack: return TroveL10n.t("moodboard.s2.action.send_back", fallback: "置于底层")
            case .remove: return TroveL10n.t("moodboard.s2.undo.remove", fallback: "移除节点")
            }
        }()
        var updated = board
        switch action {
        case .rotate(let deg):
            for i in updated.items.indices where idSet.contains(updated.items[i].id) && !updated.items[i].locked {
                updated.items[i].rotation = (updated.items[i].rotation + deg).truncatingRemainder(dividingBy: 360)
            }
        case .resetRotation:
            for i in updated.items.indices where idSet.contains(updated.items[i].id) {
                updated.items[i].rotation = 0
            }
        case .toggleLock:
            let anyUnlocked = updated.items.contains { idSet.contains($0.id) && !$0.locked }
            for i in updated.items.indices where idSet.contains(updated.items[i].id) {
                updated.items[i].locked = anyUnlocked
            }
        case .togglePositionLock:
            let lock = updated.items.contains { idSet.contains($0.id) && !$0.positionLocked }
            for i in updated.items.indices where idSet.contains(updated.items[i].id) {
                updated.items[i].positionLocked = lock
            }
        case .toggleAspectLock:
            let anyUnlocked = updated.items.contains { idSet.contains($0.id) && !$0.aspectLocked }
            for i in updated.items.indices where idSet.contains(updated.items[i].id) {
                updated.items[i].aspectLocked = anyUnlocked
            }
        case .bringToFront:
            var maxZ = (updated.items.map(\.zIndex).max() ?? 0) + 1
            for i in updated.items.indices where idSet.contains(updated.items[i].id) {
                updated.items[i].zIndex = maxZ
                maxZ += 1
            }
        case .sendToBack:
            var minZ = (updated.items.map(\.zIndex).min() ?? 0) - 1
            for i in updated.items.indices where idSet.contains(updated.items[i].id) {
                updated.items[i].zIndex = minZ
                minZ -= 1
            }
        case .remove:
            updated.items.removeAll { idSet.contains($0.id) }
        }
        guard updated != board, saveBoardEdit(updated, label: actionLabel) else { return }
        if case .remove = action {
            selectedNodeIds.subtract(idSet)
            let validIds = Set(updated.items.map(\.id))
            atlasStore.pruneOrphanEdges(validNodeIds: validIds, boardId: board.id, lib: appState.libHandle, libKey: currentLibKey)
            connectorStore.pruneOrphans(
                validNodeIds: validIds,
                boardId: board.id,
                libKey: currentLibKey
            )
        }
    }

    private func alignSelectedNodes(in board: MoodboardDoc, mode: MoodboardLayout.Alignment) {
        guard appState.guardWritableForLibraryMutation() else { return }
        let updated = MoodboardLayout.align(mode, selected: selectedNodeIds, in: board)
        guard updated != board else { return }
        saveBoardEdit(updated, label: mode.label)
    }

    // MARK: - Key & Scroll-Wheel Monitors (⌘V Paste, ⌘Z/⇧⌘Z Undo/Redo, ⌘A Select All, ⌘D Duplicate, Arrows Nudge, ⌥/⌘ Scroll Zoom)

    private func installKeyMonitor() {
        keyMonitor.detach()
        keyMonitor.attach { event in
            if PrivacyVaultController.shared.isPrivacyShieldActive {
                return event
            }
            guard let eventWin = event.window,
                  eventWin.isKeyWindow,
                  !(eventWin is NSPanel),
                  eventWin.attachedSheet == nil
            else {
                return event
            }
            if let ownWin = hostWindowRef.window, eventWin !== ownWin {
                return event
            }
            let winId = eventWin.identifier?.rawValue.lowercased() ?? ""
            if winId.contains("settings") {
                return event
            }
            let isDetachedWindow = winId.contains("detached")
            let overlaysClear = appState.lightboxItemIdx == nil
                && appState.compareItemIndices == nil
                && appState.surveyItemIndices == nil
                && !appState.showQuickJump
                && appState.activeBatchSheet == nil
                && appState.pendingInPlaceDeleteItems.isEmpty
            guard (isDetachedWindow || (appState.scope == .moodboards && overlaysClear)),
                  editingNodeId == nil,
                  !showNewBoardPrompt,
                  !showRenameBoardPrompt,
                  !showDeleteBoardConfirm
            else {
                return event
            }
            let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
            // W5: Always let Escape dismiss the Dim-in-Place filter bar even when its TextField has focus!
            if flags.isEmpty && event.keyCode == 53 && (showDimFilterBar || !atlasStore.dimFilterQuery.isEmpty) {
                dimFilterDraft = ""
                atlasStore.clearDimFilter()
                showDimFilterBar = false
                isDimFilterFocused = false
                return nil
            }
            guard !ClipboardService.isTextInputFirstResponder() else {
                return event
            }
            let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""
            // Unconditionally consume ⌘Z / ⇧⌘Z when Moodboard is active so an empty local stack
            // never leaks through to the main menu and silently triggers SQLite catalog Undo/Redo.
            if flags == [.command, .shift] && chars == "z" {
                if !redoStack.isEmpty {
                    performLocalRedo()
                }
                return nil
            }
            if flags == .command && chars == "z" {
                if !undoStack.isEmpty {
                    performLocalUndo()
                }
                return nil
            }
            if flags == [.command, .option] && chars == "i" && !selectedNodeIds.isEmpty {
                showPrecision.toggle()
                return nil
            }
            if flags == .command && chars == "a" {
                selectAllNodes(in: activeBoard)
                return nil
            }
            if flags == .command && chars == "d", !selectedNodeIds.isEmpty {
                duplicateSelectedNodes(in: activeBoard)
                return nil
            }
            if flags == .command && chars == "v" {
                pasteOntoBoard(activeBoard)
                return nil
            }
            if flags == .command && chars == "f" {
                showDimFilterBar = true
                DispatchQueue.main.async {
                    isDimFilterFocused = true
                }
                return nil
            }
            if flags.isEmpty && chars == "m" {
                showAtlasMinimap.toggle()
                return nil
            }
            if flags == .command && chars == "0" {
                if isMetalAtlasActive(for: activeBoard) {
                    sendMetalCameraCommand(.fitAll(topInset: 64.0, padding: 36.0, animated: true))
                } else {
                    fitSwiftUIFallbackBoard(board: activeBoard)
                }
                return nil
            }
            if flags == .command && (chars == "=" || chars == "+") {
                if isMetalAtlasActive(for: activeBoard) {
                    sendMetalCameraCommand(.zoomBy(1.25))
                } else {
                    zoomCanvasAroundViewportCenter(to: canvasScale * 1.25, animated: true)
                }
                return nil
            }
            if flags == .command && chars == "-" {
                if isMetalAtlasActive(for: activeBoard) {
                    sendMetalCameraCommand(.zoomBy(1.0 / 1.25))
                } else {
                    zoomCanvasAroundViewportCenter(to: canvasScale / 1.25, animated: true)
                }
                return nil
            }
            // ⌥1..⌥9: jump smoothly to saved viewport landmark; ⌃⌥1..⌥9: save current viewport landmark
            let digitSlotByKeyCode: [UInt16: Int] = [
                18: 1, 19: 2, 20: 3, 21: 4, 23: 5, 22: 6, 26: 7, 28: 8, 25: 9,
            ]
            if let slot = digitSlotByKeyCode[event.keyCode] {
                if flags == .option {
                    jumpToLandmark(slot: slot, board: activeBoard)
                    return nil
                }
                if flags == [.option, .control] {
                    saveCurrentViewportAsLandmark(slot: slot, board: activeBoard)
                    return nil
                }
            }
            if (flags.isEmpty || flags == .shift), !selectedNodeIds.isEmpty {
                let step: Double = flags.contains(.shift) ? 10.0 : 1.0
                switch event.keyCode {
                case 123: // Left Arrow
                    nudgeSelectedNodes(in: activeBoard, dx: -step, dy: 0)
                    return nil
                case 124: // Right Arrow
                    nudgeSelectedNodes(in: activeBoard, dx: step, dy: 0)
                    return nil
                case 125: // Down Arrow
                    nudgeSelectedNodes(in: activeBoard, dx: 0, dy: step)
                    return nil
                case 126: // Up Arrow
                    nudgeSelectedNodes(in: activeBoard, dx: 0, dy: -step)
                    return nil
                default:
                    break
                }
            }
            if flags.isEmpty && (event.keyCode == 51 || event.keyCode == 117), !selectedNodeIds.isEmpty {
                applyNodeAction(.remove, to: Array(selectedNodeIds), in: activeBoard)
                return nil
            }
            if flags.isEmpty && event.keyCode == 53, !selectedNodeIds.isEmpty {
                selectedNodeIds.removeAll()
                return nil
            }
            return event
        }
    }

    private func removeKeyMonitor() {
        keyMonitor.detach()
    }

    private func installScrollWheelMonitor() {
        scrollMonitorBox.detach()
        scrollMonitorBox.token = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { event in
            if PrivacyVaultController.shared.isPrivacyShieldActive {
                return event
            }
            // When MetalAtlasHostView is active, it is the SINGLE authoritative pointer-anchored zoom/pan handler.
            // Never intercept or hijack ⌘/⌥+scrollWheel from SwiftUI!
            if isMetalAtlasActive(for: activeBoard) {
                return event
            }
            let mods = event.modifierFlags.intersection([.command, .option, .control])
            guard mods == .option || mods == .command else { return event }
            guard let eventWin = event.window,
                  eventWin.isKeyWindow,
                  !(eventWin is NSPanel),
                  eventWin.attachedSheet == nil
            else {
                return event
            }
            if let ownWin = hostWindowRef.window, eventWin !== ownWin {
                return event
            }
            let winId = eventWin.identifier?.rawValue.lowercased() ?? ""
            if winId.contains("settings") { return event }
            let isDetachedWindow = winId.contains("detached")
            let overlaysClear = appState.lightboxItemIdx == nil
                && appState.compareItemIndices == nil
                && appState.surveyItemIndices == nil
                && !appState.showQuickJump
                && appState.activeBatchSheet == nil
                && appState.pendingInPlaceDeleteItems.isEmpty
            guard isDetachedWindow || (appState.scope == .moodboards && overlaysClear),
                  editingNodeId == nil,
                  !showNewBoardPrompt,
                  !showRenameBoardPrompt,
                  !showDeleteBoardConfirm
            else {
                return event
            }
            let dy = event.scrollingDeltaY
            guard abs(dy) > 0.01 else { return event }
            let normDelta = event.hasPreciseScrollingDeltas ? (dy * 0.008) : (dy * 0.06)
            let clampedDelta = max(-0.35, min(0.35, normDelta))
            let factor = CGFloat(exp(Double(clampedDelta)))
            let target = max(0.2, min(4.0, canvasScale * factor))
            zoomCanvasAroundViewportCenter(to: target, animated: false)
            return nil
        }
    }

    private func removeScrollWheelMonitor() {
        scrollMonitorBox.detach()
    }

    // MARK: - SP-1 Shared Metal Atlas Callbacks, Dim-in-Place, Landmarks (⌥1..⌥9) & Anchor Projection

    private func makeAtlasCallbacks(for board: MoodboardDoc) -> MetalAtlasCallbacks {
        MetalAtlasCallbacks(
            onSelectionChange: { nextSel in
                selectedNodeIds = nextSel
            },
            onCameraChange: { camX, camY, zoomVal, settled in
                // Only sync camera snapshot to SwiftUI `@ViewState` when settled (zero 120 Hz body rebuild storms!)
                guard settled else { return }
                let clamped = CGFloat(max(0.08, min(6.0, zoomVal)))
                let nextOff = CGSize(width: -camX * Double(clamped), height: -camY * Double(clamped))
                canvasScale = clamped
                scaleBase = clamped
                settledCanvasScale = clamped
                canvasOffset = nextOff
                dragStartOffset = nextOff
                zoomReadoutStore.zoomPercent = Int((Double(clamped) * 100.0).rounded())
            },
            onCommitMove: { movingIds, dx, dy in
                guard appState.guardWritableForLibraryMutation() else { return }
                var updated = activeBoard
                var moved = false
                for i in updated.items.indices where movingIds.contains(updated.items[i].id) && updated.items[i].canMove {
                    updated.items[i].x += dx
                    updated.items[i].y += dy
                    moved = true
                }
                guard moved else { return }
                saveBoardEdit(updated, label: TroveL10n.t("moodboard.undo.move", fallback: "移动节点"))
            },
            onCommitResize: { nodeId, newW, newH in
                commitResize(board: activeBoard, nodeId: nodeId, newW: newW, newH: newH)
            },
            onOpenLightbox: { itemId in
                guard !appState.isItemHiddenInLockedVault(itemId: itemId),
                      let idx = appState.itemIndex(forItemId: itemId)
                else { return }
                appState.openLightbox(itemIdx: idx)
            },
            onDoubleClickImage: { itemId in
                guard !appState.isItemHiddenInLockedVault(itemId: itemId),
                      let idx = appState.itemIndex(forItemId: itemId)
                else { return }
                appState.performAssetOpenTrigger(.doubleClick, targetItemIdx: idx)
            },
            onEditNode: { node in
                beginEditingNode(node)
            },
            onJumpBackToBook: { node in
                guard !appState.isItemHiddenInLockedVault(itemId: node.itemId) else { return }
                MoodboardPageExcerptService.jumpBackToBook(node: node, appState: appState)
            },
            onToggleAnchor: { nodeId in
                let locked = atlasStore.toggleAnchor(
                    nodeId: nodeId,
                    boardId: board.id,
                    lib: appState.libHandle,
                    libKey: currentLibKey
                )
                appState.showToast(
                    locked
                        ? TroveL10n.t("atlas.toast.anchor_locked_one", fallback: "已将该节点锁定为空间锚点")
                        : TroveL10n.t("atlas.toast.anchor_unlocked_one", fallback: "已解除该节点的空间锚点")
                )
            },
            onCrystallizeFrame: { frame, target in
                _ = atlasStore.crystallizeFrame(frame, in: activeBoard, as: target, appState: appState)
            },
            onToggleEdgeBetweenSelected: { fromId, toId in
                toggleConnectorBetweenSelected(board: activeBoard, fromId: fromId, toId: toId)
            },
            onNodeAction: { action, ids in
                applyNodeAction(action, to: ids, in: activeBoard)
            },
            onCopySwatchHex: { hex in
                TrovePasteboard.copy(hex)
                appState.showToast(TroveL10n.f("moodboard.toast.copied_swatch", fallback: "已复制主色 %@", hex))
            },
            onRevealInWall: { itemId in
                guard !appState.isItemHiddenInLockedVault(itemId: itemId),
                      let idx = appState.itemIndex(forItemId: itemId)
                else { return }
                appState.setScope(.all, pushHistory: true)
                appState.setSelection([idx], primary: idx)
                appState.pendingScrollAnchor = (idx, -120.0)
                appState.runQueryAndLayout()
                appState.showToast(TroveL10n.t("atlas.toast.revealed_in_wall", fallback: "已在图墙中定位该素材"))
            },
            onAddToVisualTrail: { itemId in
                guard appState.isWritable else {
                    appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
                    return
                }
                let store = VisualTrailsStore.store(for: appState)
                store.ensureLoaded(for: appState)
                if store.addStep(assetId: itemId, note: "", appState: appState) != nil {
                    appState.showToast(
                        TroveL10n.f("trails.toast.added_assets", fallback: "已将 %d 项加入当前探索轨迹", 1),
                        severity: .success
                    )
                }
            },
            onEmptyCanvasAddNote: { worldPt in
                addNoteNode(to: activeBoard, at: worldPt)
            },
            onEmptyCanvasAddFrame: { worldPt in
                addFrameNode(to: activeBoard, at: worldPt)
            },
            onEmptyCanvasPaste: {
                pasteOntoBoard(activeBoard)
            },
            onEmptyCanvasSaveLandmark: {
                let existingSlots = Set(atlasStore.landmarks(forBoardId: activeBoard.id).map(\.slot))
                let nextSlot = (1...9).first(where: { !existingSlots.contains($0) }) ?? 1
                saveCurrentViewportAsLandmark(slot: nextSlot, board: activeBoard)
            }
        )
    }

    private func dimInPlaceFilterPill(board: MoodboardDoc) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "line.3.horizontal.decrease.circle.fill")
                .font(.caption)
                .foregroundStyle(Color.accentColor)
                .accessibilityHidden(true)

            TextField(
                TroveL10n.t("atlas.dim_filter.placeholder", fallback: "画布保位过滤（原位压暗未命中，绝不移动坐标）…"),
                text: $dimFilterDraft
            )
            .textFieldStyle(.plain)
            .font(.caption)
            .focused($isDimFilterFocused)
            .frame(minWidth: 220, maxWidth: 340)
            .accessibilityLabel(TroveL10n.t("atlas.dim_filter.a11y", fallback: "画布保位过滤关键词"))
            .onExitCommand {
                dimFilterDraft = ""
                atlasStore.clearDimFilter()
                showDimFilterBar = false
                isDimFilterFocused = false
            }
            .onAppear {
                DispatchQueue.main.async {
                    isDimFilterFocused = true
                }
            }
            .troveOnChange(of: dimFilterDraft) { _, next in
                atlasStore.updateDimFilter(query: next, board: board, appState: appState)
            }

            if atlasStore.isDimFilterRunning {
                ProgressView()
                    .controlSize(.mini)
            } else if atlasStore.dimFilterMatchedNodeIds != nil {
                Text(
                    TroveL10n.f(
                        "atlas.dim_filter.match_count",
                        fallback: "%lld / %lld 命中",
                        atlasStore.dimFilterMatchedCount,
                        board.items.count
                    )
                )
                .font(.caption2.monospacedDigit().weight(.medium))
                .foregroundStyle(.secondary)
            }

            Button {
                dimFilterDraft = ""
                atlasStore.clearDimFilter()
                showDimFilterBar = false
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help(TroveL10n.t("atlas.dim_filter.close", fallback: "清除并关闭保位过滤"))
            .accessibilityLabel(TroveL10n.t("atlas.dim_filter.close", fallback: "清除并关闭保位过滤"))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .troveGlassCapsule(interactive: true)
    }

    private func landmarksPopoverView(board: MoodboardDoc) -> some View {
        let saved = atlasStore.landmarks(forBoardId: board.id)
        let savedBySlot = Dictionary(uniqueKeysWithValues: saved.map { ($0.slot, $0) })

        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Label(
                    TroveL10n.t("atlas.landmarks.title", fallback: "视口空间地标"),
                    systemImage: "bookmark.fill"
                )
                .font(.headline)
                Spacer()
                Text("⌥1–9")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            TextField(
                TroveL10n.t("atlas.landmarks.name_ph", fallback: "地标名称（保存新槽位时使用，留空自动命名）"),
                text: $landmarkNameDraft
            )
            .textFieldStyle(.roundedBorder)
            .font(.caption)
            .accessibilityLabel(TroveL10n.t("atlas.landmarks.name_a11y", fallback: "地标名称"))

            VStack(spacing: 4) {
                ForEach(1...9, id: \.self) { slot in
                    let lm = savedBySlot[slot]
                    HStack(spacing: 8) {
                        Text("⌥\(slot)")
                            .font(.caption.monospacedDigit().weight(.semibold))
                            .foregroundStyle(lm != nil ? Color.accentColor : Color.secondary)
                            .frame(minWidth: 28, alignment: .leading)

                        if let lm {
                            Button {
                                jumpToLandmark(slot: slot, board: board)
                                showLandmarksPopover = false
                            } label: {
                                HStack(spacing: 4) {
                                    Text(lm.name)
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Spacer(minLength: 4)
                                    Text("\(Int((lm.zoom * 100).rounded()))%")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .help(TroveL10n.f("atlas.landmarks.jump_help", fallback: "瞬跳至地标「%@」(⌥%lld)", lm.name, slot))
                        } else {
                            Text(TroveL10n.t("atlas.landmarks.empty_slot", fallback: "空槽位"))
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }

                        Button {
                            saveCurrentViewportAsLandmark(slot: slot, board: board)
                        } label: {
                            Image(systemName: lm != nil ? "arrow.triangle.2.circlepath" : "plus.circle")
                                .font(.caption)
                                .foregroundStyle(Color.accentColor)
                        }
                        .buttonStyle(.plain)
                        .help(TroveL10n.f("atlas.landmarks.save_help", fallback: "将当前视口保存到槽位 ⌥%lld (⌃⌥%lld)", slot, slot))
                        .accessibilityLabel(TroveL10n.f("atlas.landmarks.save_a11y", fallback: "保存视口至地标 %lld", slot))

                        if lm != nil {
                            Button(role: .destructive) {
                                atlasStore.removeLandmark(
                                    slot: slot,
                                    boardId: board.id,
                                    lib: appState.libHandle,
                                    libKey: currentLibKey
                                )
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .help(TroveL10n.f("atlas.landmarks.clear_help", fallback: "清除地标 ⌥%lld", slot))
                            .accessibilityLabel(TroveL10n.f("atlas.landmarks.clear_a11y", fallback: "清除地标 %lld", slot))
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        TroveGlassTokens.recessedWellFill.opacity(lm != nil ? 0.9 : 0.45),
                        in: RoundedRectangle(cornerRadius: TroveGlassTokens.chipRadius, style: .continuous)
                    )
                }
            }
        }
        .padding(12)
        .frame(width: 312)
        .troveGlassPanel(edge: .floating)
    }

    private func saveCurrentViewportAsLandmark(slot: Int, board: MoodboardDoc) {
        // W5: Prefer exact live Metal camera state (even mid-inertia) instead of settled-only SwiftUI state
        let safeZoom: Double
        let camX: Double
        let camY: Double
        if isMetalAtlasActive(for: board) && zoomReadoutStore.hasLiveCamera {
            safeZoom = max(0.08, zoomReadoutStore.liveZoom)
            camX = zoomReadoutStore.liveCamX
            camY = zoomReadoutStore.liveCamY
        } else {
            safeZoom = max(0.08, Double(canvasScale))
            camX = -Double(canvasOffset.width) / safeZoom
            camY = -Double(canvasOffset.height) / safeZoom
        }
        let name = landmarkNameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let selectedFrame = selectedNodes.first(where: { $0.kind == .frame })
        let resolvedName = !name.isEmpty ? name : (selectedFrame?.title ?? "")
        atlasStore.saveLandmark(
            slot: slot,
            name: resolvedName,
            camX: camX,
            camY: camY,
            zoom: safeZoom,
            frameId: selectedFrame?.id,
            boardId: board.id,
            lib: appState.libHandle,
            libKey: currentLibKey
        )
        landmarkNameDraft = ""
        appState.showToast(
            TroveL10n.f("atlas.landmarks.saved_toast", fallback: "已保存视口地标 ⌥%d", slot),
            severity: .success
        )
    }

    private func jumpToLandmark(slot: Int, board: MoodboardDoc) {
        guard let lm = atlasStore.landmark(slot: slot, boardId: board.id) else {
            appState.showToast(
                TroveL10n.f("atlas.landmarks.missing_toast", fallback: "地标 ⌥%d 尚未设置（按 ⌃⌥%d 保存当前视口）", slot, slot),
                severity: .info
            )
            return
        }
        if atlasStore.preferMetalCanvas && appState.mediaPipeline != nil {
            pendingLandmarkFlight = lm
            pendingLandmarkFlightSeq &+= 1
        } else {
            let z = CGFloat(max(0.08, min(6.0, lm.zoom)))
            let off = CGSize(width: -lm.camX * Double(z), height: -lm.camY * Double(z))
            troveWithAnimation(enabled: appState.displayOptions.enableAnimations, reduceMotion: reduceMotion, .spring(duration: 0.28)) {
                canvasScale = z
                scaleBase = z
                settledCanvasScale = z
                canvasOffset = off
                dragStartOffset = off
            }
        }
        appState.showToast(
            TroveL10n.f("atlas.landmarks.jumped_toast", fallback: "已切换至地标 ⌥%d · %@", slot, lm.name)
        )
    }

    private func runAnchorConstrainedProjection(board: MoodboardDoc) {
        guard appState.guardWritableForLibraryMutation() else { return }
        let boardId = board.id
        semanticWorkbenchTask?.cancel()
        semanticWorkbenchTask = Task { @MainActor in
            guard let res = await atlasStore.projectUnanchoredNodes(board: board, appState: appState) else {
                appState.showToast(
                    TroveL10n.t("atlas.project.no_nodes", fallback: "需要至少 2 个可视化素材节点且存在未锁定节点才可执行锚点投影"),
                    severity: .info
                )
                return
            }
            guard !Task.isCancelled, appState.isWritable,
                  var updated = appState.extendedMeta.doc.moodboards.first(where: { $0.id == boardId })
            else { return }
            pushUndoSnapshot(label: TroveL10n.t("atlas.undo.anchor_project", fallback: "锚点约束图集投影"))
            updated.items = res.updatedNodes
            _ = appState.extendedMeta.upsertMoodboard(updated)
            let modeLabel = res.usedSemanticVectors ? appState.aiModels.activeSemanticPackId : "OKLab"
            appState.showToast(
                TroveL10n.f(
                    "atlas.project.done_toast",
                    fallback: "已保持 %d 个锚点不变，按 %@ 相似度投影 %d 个节点（支持 ⌘Z 撤销）",
                    res.anchorCount,
                    modeLabel,
                    res.projectedCount
                ),
                severity: .success
            )
        }
    }

    // MARK: - High-Resolution PNG & PDF Export (Off-MainActor)

    func locateNode(_ node: MoodboardNode) {
        selectedNodeIds = [node.id]
        let zoom = min(1.5, max(0.08, min(viewportSize.width / max(80, node.w), viewportSize.height / max(80, node.h)) * 0.7))
        let x = node.x + node.w * 0.5 - viewportSize.width / (2 * zoom)
        let y = node.y + node.h * 0.5 - viewportSize.height / (2 * zoom)
        if isMetalAtlasActive(for: activeBoard) {
            sendMetalCameraCommand(.setCamera(camX: x, camY: y, zoom: zoom, animated: !reduceMotion))
        } else {
            canvasScale = zoom
            settledCanvasScale = zoom
            scaleBase = zoom
            canvasOffset = CGSize(width: -x * zoom, height: -y * zoom)
            dragStartOffset = canvasOffset
        }
    }

    private func replaceLink(node: MoodboardNode, with id: String, review: MoodboardLinkReview) {
        var board = activeBoard
        guard board.id == review.boardID, let idx = board.items.firstIndex(of: node), !node.locked,
              !appState.isItemHiddenInLockedVault(itemId: id), appState.guardWritableForLibraryMutation() else { return }
        board.items[idx].itemId = id
        board.items[idx].kind = .image
        board.items[idx].excerptImagePath = nil
        board.items[idx].sourcePageNumber = nil
        guard saveBoardEdit(board, label: TroveL10n.t("delivery.board.replace", fallback: "替换引用")) else { return }
        linkReview = nil
        selectedNodeIds = [node.id]
        checkBoard(activeBoard, purpose: review.purpose)
    }

    private func checkBoard(_ board: MoodboardDoc, purpose: MoodboardLinkReview.Purpose, allowed: Set<String> = []) {
        guard !isExportingBoard, !board.items.isEmpty else { return }
        let key = currentLibKey
        let conns = connectorStore.connectors(forBoardId: board.id, libKey: key)
        let input = MoodboardCanvasExporter.collectRenderInputs(board: board, appState: appState, connectors: conns)
        guard input.nodes.count == board.items.count else {
            appState.showToast(TroveL10n.t("delivery.board.blocked", fallback: "画板包含已锁定的私密素材，请先解锁再导出。"), severity: .warning)
            return
        }
        isExportingBoard = true
        Task { @MainActor in
            defer { isExportingBoard = false }
            let missing = await Task.detached(priority: .userInitiated) {
                MoodboardCanvasExporter.missingImageIDs(in: input.nodes)
            }.value
            guard key == currentLibKey, activeBoard.id == board.id else { return }
            guard activeBoard == board else {
                appState.showToast(TroveL10n.t("delivery.board.changed", fallback: "画板内容已更改，请重新检查。"), severity: .warning)
                return
            }
            if !missing.isSubset(of: allowed) {
                linkReview = MoodboardLinkReview(boardID: board.id, missing: board.items.filter { missing.contains($0.id) }, purpose: purpose)
                return
            }
            guard purpose != .check else {
                appState.showToast(TroveL10n.t("delivery.board.noIssues", fallback: "图片引用均可用"), severity: .success)
                return
            }
            let png = purpose == .png
            let ext = png ? "png" : "pdf"
            guard let destination = TroveFilePanel.saveFile(
                title: png ? TroveL10n.t("moodboard.export.png_title", fallback: "导出高清情绪板 PNG (2× · Display P3)")
                           : TroveL10n.t("moodboard.export.pdf_title", fallback: "导出情绪板 PDF"),
                defaultName: "\(board.name).\(ext)", allowedContentTypes: [png ? .png : .pdf]
            ) else { return }
            guard !ImportPipelineController.isSameOrInsideLibrary(destination, libraryPath: appState.libraryPath) else {
                appState.showToast(TroveL10n.t("export.err.inside_lib", fallback: "导出目标目录不能位于当前资源库内"), severity: .warning)
                return
            }
            let data = await Task.detached(priority: .userInitiated) {
                png ? MoodboardCanvasExporter.renderPNGDataSync(nodes: input.nodes, connectors: input.connectors, isDark: input.isDark, allowedBlanks: missing)
                    : MoodboardCanvasExporter.renderPDFDataSync(nodes: input.nodes, connectors: input.connectors, isDark: false, allowedBlanks: missing)
            }.value
            guard key == currentLibKey, activeBoard.id == board.id else { return }
            guard let data else {
                appState.showToast(TroveL10n.t("delivery.failed", fallback: "导出失败"), severity: .error)
                return
            }
            guard MoodboardNodeCacheBuilder.sortedVisibleNodes(for: board, appState: appState).count == board.items.count else {
                appState.showToast(TroveL10n.t("delivery.board.blocked", fallback: "画板包含已锁定的私密素材，请先解锁再导出。"), severity: .warning)
                return
            }
            do {
                try await Task.detached(priority: .userInitiated) { try data.write(to: destination, options: .atomic) }.value
                guard key == currentLibKey else { return }
                appState.showToast(
                    missing.isEmpty ? TroveL10n.f("delivery.board.done", fallback: "已导出情绪板 %@", ext.uppercased()) : TroveL10n.f("delivery.board.partial", fallback: "已导出画板，保留了 %d 个缺图空位", missing.count),
                    severity: missing.isEmpty ? .success : .warning,
                    viewActionTitle: TroveL10n.t("common.show_in_finder", fallback: "在访达中显示")
                ) { NSWorkspace.shared.activateFileViewerSelecting([destination]) }
            } catch {
                if key == currentLibKey { appState.showToast(error.localizedDescription, severity: .error) }
            }
        }
    }

    static func colorFromHex(_ hex: String) -> Color {
        Color(nsColor: nsColorFromHex(hex))
    }

    static func nsColorFromHex(_ hex: String) -> NSColor {
        var clean = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if clean.hasPrefix("#") { clean.removeFirst() }
        guard clean.count == 6, let val = UInt64(clean, radix: 16) else {
            return NSColor.systemYellow.withAlphaComponent(0.85)
        }
        let r = CGFloat((val >> 16) & 0xFF) / 255.0
        let g = CGFloat((val >> 8) & 0xFF) / 255.0
        let b = CGFloat(val & 0xFF) / 255.0
        return NSColor(srgbRed: r, green: g, blue: b, alpha: 1.0)
    }
}

// MARK: - Subtle Infinite Canvas Dot Grid

private struct MoodboardDotGrid: View {
    let scale: CGFloat
    let offset: CGSize

    var body: some View {
        Canvas { ctx, size in
            let step = max(18.0, 28.0 * scale)
            let startX = offset.width.truncatingRemainder(dividingBy: step)
            let startY = offset.height.truncatingRemainder(dividingBy: step)
            let firstX = startX < 0 ? startX + step : startX
            let firstY = startY < 0 ? startY + step : startY
            var dots = Path()
            var x = firstX
            while x < size.width {
                var y = firstY
                while y < size.height {
                    dots.addEllipse(in: CGRect(x: x - 1, y: y - 1, width: 2, height: 2))
                    y += step
                }
                x += step
            }
            ctx.fill(dots, with: .color(.secondary.opacity(0.45)))
        }
    }
}
