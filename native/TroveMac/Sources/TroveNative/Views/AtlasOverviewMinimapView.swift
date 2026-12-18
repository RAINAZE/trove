import SwiftUI

// MARK: - W12: Spatial Atlas Interactive Overview Minimap (Leaf View, <= 15 Hz Camera Sync)

struct AtlasOverviewMinimapView: View {
    @ObservedObject var zoomReadoutStore: AtlasZoomReadoutStore
    let nodes: [MoodboardNode]
    let selectedNodeIds: Set<String>
    let landmarks: [AtlasViewportLandmark]
    let fallbackScale: Double
    let fallbackOffset: CGSize
    let viewportSize: CGSize
    let onNavigateToWorld: (_ camX: Double, _ camY: Double) -> Void
    let onSelectLandmark: (_ slot: Int) -> Void
    let onClose: () -> Void

    private let mapW: CGFloat = 176
    private let mapH: CGFloat = 114
    private let pad: CGFloat = 10

    private var worldBounds: CGRect {
        var minX = Double.greatestFiniteMagnitude
        var minY = Double.greatestFiniteMagnitude
        var maxX = -Double.greatestFiniteMagnitude
        var maxY = -Double.greatestFiniteMagnitude
        for n in nodes {
            minX = min(minX, n.x)
            minY = min(minY, n.y)
            maxX = max(maxX, n.x + max(40.0, n.w))
            maxY = max(maxY, n.y + max(40.0, n.h))
        }
        for lm in landmarks {
            minX = min(minX, lm.camX)
            minY = min(minY, lm.camY)
            maxX = max(maxX, lm.camX + 200.0)
            maxY = max(maxY, lm.camY + 140.0)
        }
        guard minX.isFinite, minY.isFinite, maxX > minX, maxY > minY else {
            return CGRect(x: 0, y: 0, width: 1200, height: 800)
        }
        let marginX = max(120.0, (maxX - minX) * 0.08)
        let marginY = max(120.0, (maxY - minY) * 0.08)
        return CGRect(
            x: minX - marginX,
            y: minY - marginY,
            width: max(320.0, (maxX - minX) + marginX * 2.0),
            height: max(240.0, (maxY - minY) + marginY * 2.0)
        )
    }

    private var activeCamera: (camX: Double, camY: Double, zoom: Double, vpW: Double, vpH: Double) {
        let _ = zoomReadoutStore.minimapCameraTick
        if zoomReadoutStore.hasLiveCamera {
            let z = max(0.08, zoomReadoutStore.liveZoom)
            return (
                zoomReadoutStore.liveCamX,
                zoomReadoutStore.liveCamY,
                z,
                Double(max(120.0, zoomReadoutStore.liveViewportSize.width)),
                Double(max(120.0, zoomReadoutStore.liveViewportSize.height))
            )
        }
        let z = max(0.08, fallbackScale)
        return (
            -Double(fallbackOffset.width) / z,
            -Double(fallbackOffset.height) / z,
            z,
            Double(max(120.0, viewportSize.width)),
            Double(max(120.0, viewportSize.height))
        )
    }

    var body: some View {
        let bounds = worldBounds
        let usableW = mapW - pad * 2
        let usableH = mapH - pad * 2
        let scale = min(usableW / max(1.0, bounds.width), usableH / max(1.0, bounds.height))
        let drawW = bounds.width * scale
        let drawH = bounds.height * scale
        let offX = pad + (usableW - drawW) * 0.5
        let offY = pad + (usableH - drawH) * 0.5
        let cam = activeCamera

        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Image(systemName: "map.fill")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                Text(TroveL10n.t("atlas.minimap.title", fallback: "画布总览"))
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text("\(zoomReadoutStore.zoomPercent)%")
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(.tertiary)
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 16, height: 16)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help(TroveL10n.t("atlas.minimap.close_help", fallback: "关闭画布总览 (M)"))
                .accessibilityLabel(TroveL10n.t("atlas.minimap.close_help", fallback: "关闭画布总览 (M)"))
            }
            .padding(.horizontal, 8)
            .padding(.top, 6)

            ZStack(alignment: .topLeading) {
                Canvas { ctx, _ in
                    // 1. Frames first (subtle backdrop)
                    for n in nodes where n.kind == .frame {
                        let rx = offX + (n.x - bounds.minX) * scale
                        let ry = offY + (n.y - bounds.minY) * scale
                        let rw = max(3.0, n.w * scale)
                        let rh = max(3.0, n.h * scale)
                        let rect = CGRect(x: rx, y: ry, width: rw, height: rh)
                        ctx.fill(Path(roundedRect: rect, cornerRadius: 2), with: .color(Color.accentColor.opacity(0.14)))
                        ctx.stroke(Path(roundedRect: rect, cornerRadius: 2), with: .color(Color.accentColor.opacity(0.35)), lineWidth: 0.6)
                    }
                    // 2. Content nodes
                    for n in nodes where n.kind != .frame {
                        let rx = offX + (n.x - bounds.minX) * scale
                        let ry = offY + (n.y - bounds.minY) * scale
                        let rw = max(2.5, n.w * scale)
                        let rh = max(2.5, n.h * scale)
                        let rect = CGRect(x: rx, y: ry, width: rw, height: rh)
                        let isSel = selectedNodeIds.contains(n.id)
                        let fill: Color = isSel ? Color.accentColor : (n.kind == .note ? Color.orange.opacity(0.70) : Color.primary.opacity(0.42))
                        ctx.fill(Path(roundedRect: rect, cornerRadius: 1), with: .color(fill))
                    }
                    // 3. Live viewport frustum rectangle
                    let vpWorldW = cam.vpW / cam.zoom
                    let vpWorldH = cam.vpH / cam.zoom
                    let vx = offX + (cam.camX - bounds.minX) * scale
                    let vy = offY + (cam.camY - bounds.minY) * scale
                    let vw = max(10.0, vpWorldW * scale)
                    let vh = max(8.0, vpWorldH * scale)
                    let vpRect = CGRect(x: vx, y: vy, width: vw, height: vh)
                    ctx.fill(Path(roundedRect: vpRect, cornerRadius: 2), with: .color(Color.accentColor.opacity(0.12)))
                    ctx.stroke(Path(roundedRect: vpRect, cornerRadius: 2), with: .color(Color.accentColor), lineWidth: 1.2)
                }
                .frame(width: mapW, height: mapH)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            let worldClickX = bounds.minX + Double((value.location.x - offX) / max(1e-6, scale))
                            let worldClickY = bounds.minY + Double((value.location.y - offY) / max(1e-6, scale))
                            let targetCamX = worldClickX - (cam.vpW / cam.zoom) * 0.5
                            let targetCamY = worldClickY - (cam.vpH / cam.zoom) * 0.5
                            onNavigateToWorld(targetCamX, targetCamY)
                        }
                )

                // 4. Clickable ⌥1..⌥9 landmark pins
                ForEach(landmarks) { lm in
                    let px = max(8, min(mapW - 8, offX + (lm.camX - bounds.minX) * scale))
                    let py = max(8, min(mapH - 8, offY + (lm.camY - bounds.minY) * scale))
                    Button {
                        onSelectLandmark(lm.slot)
                    } label: {
                        Text("\(lm.slot)")
                            .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(.white)
                            .frame(width: 14, height: 14)
                            .background(Color.orange, in: Circle())
                            .overlay(Circle().strokeBorder(Color.white.opacity(0.75), lineWidth: 0.7))
                            .shadow(color: .black.opacity(0.25), radius: 2, y: 1)
                    }
                    .buttonStyle(.plain)
                    .position(x: px, y: py)
                    .help(
                        lm.name.isEmpty
                            ? TroveL10n.f("atlas.minimap.landmark_tip", fallback: "跳转至地标 ⌥%d", lm.slot)
                            : TroveL10n.f("atlas.minimap.landmark_named_tip", fallback: "跳转至「%@」(⌥%d)", lm.name, lm.slot)
                    )
                }
            }
            .frame(width: mapW, height: mapH)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .padding(.horizontal, 6)
            .padding(.bottom, 6)
        }
        .troveGlassPanel(edge: .floating)
        .onAppear {
            zoomReadoutStore.isMinimapObserving = true
            zoomReadoutStore.minimapCameraTick &+= 1
        }
        .onDisappear {
            zoomReadoutStore.isMinimapObserving = false
        }
    }
}
