import AppKit
import AVFoundation
import Combine
import CoreText
import Foundation
import Metal
import QuartzCore
import SceneKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - 5. Dual-3D Model Synchronized Camera Look-Dev Compare Stage

struct Dual3DModelCompareStageView: View {
    let modelAURL: URL
    let modelATitle: String
    let modelBURL: URL
    let modelBTitle: String
    let libHandle: TroveLibraryHandle?
    var vaultFilter: StageVaultFilter = .none
    let onSwapModels: () -> Void
    let onToast: (String, ToastSeverity) -> Void

    @ObservedObject private var stageEnv = SpatialStageEnvironment.shared
    @StateObject private var cameraSync = SpatialSyncedCameraCoordinator()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @ViewState private var shadingMode: Model3DShadingMode = .shaded
    @ViewState private var autoRotate: Bool = false
    @ViewState private var isAnimPlaying: Bool = true
    @ViewState private var resetToken: Int = 0
    @ViewState private var loadStateA: Spatial3DLoadState = .loading
    @ViewState private var loadStateB: Spatial3DLoadState = .loading

    @ViewState private var showLookDevPopover: Bool = false
    @ViewState private var isLoadingLookDev: Bool = false
    @ViewState private var pbrCandidates: [Spatial3DMaterialStageView.LibraryLookDevCandidate] = []
    @ViewState private var hdriCandidates: [Spatial3DMaterialStageView.LibraryLookDevCandidate] = []

    var body: some View {
        VStack(spacing: 10) {
            // Look-Dev & Synced Camera Control Strip
            HStack(spacing: 10) {
                Picker("", selection: $shadingMode) {
                    ForEach(Model3DShadingMode.allCases) { m in
                        Text(m.label).tag(m)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 224)

                Toggle(isOn: $cameraSync.syncEnabled) {
                    Label(TroveL10n.t("compare.3d.sync_camera", fallback: "同步相机"), systemImage: "camera.viewfinder")
                        .font(.caption.weight(.semibold))
                }
                .toggleStyle(.switch)
                .controlSize(.small)

                Button {
                    resetToken += 1
                } label: {
                    Label(TroveL10n.t("spatial.3d.reset_view", fallback: "复位视角"), systemImage: "arrow.counterclockwise")
                        .font(.caption)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button {
                    autoRotate.toggle()
                } label: {
                    Label(TroveL10n.t("spatial.3d.turntable", fallback: "自动旋转"), systemImage: "rotate.3d")
                        .font(.caption)
                }
                .buttonStyle(.bordered)
                .tint(autoRotate ? .accentColor : nil)
                .controlSize(.small)

                let animLabel = isAnimPlaying
                    ? TroveL10n.t("compare.3d.pause_anim", fallback: "暂停模型动画")
                    : TroveL10n.t("compare.3d.play_anim", fallback: "播放模型动画")
                Button {
                    isAnimPlaying.toggle()
                } label: {
                    Label(animLabel, systemImage: isAnimPlaying ? "pause.fill" : "play.fill")
                        .labelStyle(.iconOnly)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help(animLabel)

                Spacer(minLength: 4)

                Button {
                    showLookDevPopover.toggle()
                    if showLookDevPopover { loadLookDevLibrary() }
                } label: {
                    Label(
                        TroveL10n.t("spatial.lookdev.button", fallback: "Look-Dev 材质/光"),
                        systemImage: "sparkles.rectangle.stack"
                    )
                    .font(.caption.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .tint((stageEnv.activePBRTryOn != nil || stageEnv.activeHDRIPath != nil) ? .cyan : nil)
                .controlSize(.small)
                .popover(isPresented: $showLookDevPopover, arrowEdge: .bottom) {
                    dualLookDevPopover
                }

                Button {
                    onSwapModels()
                } label: {
                    Image(systemName: "arrow.left.arrow.right")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help(TroveL10n.t("compare.3d.swap_help", fallback: "交换 A / B 模型"))
                .accessibilityLabel(TroveL10n.t("compare.3d.swap_help", fallback: "交换 A / B 模型"))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .troveDarkStageGlassCard(cornerRadius: 12, interactive: false)

            // Side-by-side Synced 3D Viewports
            HStack(spacing: 12) {
                modelPane(
                    badge: "A",
                    badgeColor: Color.accentColor,
                    title: modelATitle,
                    url: modelAURL,
                    peerID: "compare_3d_A",
                    loadState: loadStateA,
                    onStateChange: { loadStateA = $0 }
                )
                modelPane(
                    badge: "B",
                    badgeColor: Color.orange,
                    title: modelBTitle,
                    url: modelBURL,
                    peerID: "compare_3d_B",
                    loadState: loadStateB,
                    onStateChange: { loadStateB = $0 }
                )
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            // 3D Geometry Stats Diff Bar
            if case .loaded(let sA) = loadStateA, case .loaded(let sB) = loadStateB {
                HStack(spacing: 16) {
                    diffMetric(
                        label: TroveL10n.t("spatial.hud.tris", fallback: "三角面"),
                        valA: TroveFormat.count(sA.triangleCount),
                        valB: TroveFormat.count(sB.triangleCount)
                    )
                    diffMetric(
                        label: TroveL10n.t("spatial.hud.verts", fallback: "顶点"),
                        valA: TroveFormat.count(sA.vertexCount),
                        valB: TroveFormat.count(sB.vertexCount)
                    )
                    diffMetric(
                        label: TroveL10n.t("spatial.hud.mats", fallback: "材质"),
                        valA: "\(sA.materialCount)",
                        valB: "\(sB.materialCount)"
                    )
                    if sA.boneCount > 0 || sB.boneCount > 0 {
                        diffMetric(
                            label: TroveL10n.t("spatial.hud.bones", fallback: "骨骼"),
                            valA: "\(sA.boneCount)",
                            valB: "\(sB.boneCount)"
                        )
                    }
                    if sA.morphTargetCount > 0 || sB.morphTargetCount > 0 {
                        diffMetric(
                            label: TroveL10n.t("spatial.hud.morphs", fallback: "变形"),
                            valA: "\(sA.morphTargetCount)",
                            valB: "\(sB.morphTargetCount)"
                        )
                    }
                    Spacer()
                    if let tryOn = stageEnv.activePBRTryOn {
                        Text("PBR: \(tryOn.title)")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.cyan)
                    }
                    if let hdri = stageEnv.activeHDRITitle {
                        Text("IBL: \(hdri)")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.orange)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .troveDarkStageGlassCard(cornerRadius: 10, interactive: false)
            }
        }
        .troveOnChange(of: vaultFilter) { _, _ in
            pbrCandidates = []
            hdriCandidates = []
            if showLookDevPopover { loadLookDevLibrary() }
        }
    }

    private func modelPane(
        badge: String,
        badgeColor: Color,
        title: String,
        url: URL,
        peerID: String,
        loadState: Spatial3DLoadState,
        onStateChange: @escaping (Spatial3DLoadState) -> Void
    ) -> some View {
        ZStack {
            SpatialEnhanced3DViewport(
                modelURL: url,
                shadingMode: shadingMode,
                autoRotate: autoRotate && !reduceMotion,
                isAnimationPlaying: isAnimPlaying,
                resetCameraToken: resetToken,
                reduceMotion: reduceMotion,
                envHDRIPath: stageEnv.activeHDRIPath,
                envIntensity: stageEnv.environmentIntensity,
                pbrTryOn: stageEnv.activePBRTryOn,
                cameraSync: cameraSync,
                cameraSyncPeerID: peerID,
                onLoadStateChanged: onStateChange
            )

            if case .loading = loadState {
                ProgressView()
                    .padding(12)
                    .troveDarkStageGlassPill(interactive: false)
            } else if case .failed(let msg) = loadState {
                Text(msg)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .padding(12)
                    .troveDarkStageGlassPill(interactive: false)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(TroveGlassTokens.darkStageBorder, lineWidth: 0.75)
        )
        .overlay(alignment: .topLeading) {
            HStack(spacing: 6) {
                Text(badge)
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(badgeColor, in: Capsule())
                Text(title)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Color.black.opacity(0.62), in: Capsule())
            .padding(10)
            .allowsHitTesting(false)
        }
    }

    private func diffMetric(label: String, valA: String, valB: String) -> some View {
        HStack(spacing: 5) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(valA)
                .font(.caption2.monospacedDigit().weight(.semibold))
                .foregroundStyle(Color.accentColor)
            Text("/")
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(valB)
                .font(.caption2.monospacedDigit().weight(.semibold))
                .foregroundStyle(.orange)
        }
    }

    private var dualLookDevPopover: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label(TroveL10n.t("spatial.lookdev.title", fallback: "3D Look-Dev 联动试穿"), systemImage: "sparkles.rectangle.stack")
                    .font(.headline)
                Spacer()
                if isLoadingLookDev { ProgressView().controlSize(.small) }
            }

            HStack {
                Text(TroveL10n.t("spatial.lookdev.pbr_section", fallback: "库内 PBR 材质试穿"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if stageEnv.activePBRTryOn != nil {
                    Button(TroveL10n.t("spatial.lookdev.restore_original", fallback: "恢复模型原材质")) {
                        stageEnv.clearActivePBRTryOn()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
            }

            if pbrCandidates.isEmpty {
                Text(TroveL10n.t("spatial.lookdev.pbr_empty", fallback: "当前库未发现可用 PBR 材质束（支持 PBR 纹理组或 .mtlx）"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else {
                ScrollView {
                    VStack(spacing: 4) {
                        ForEach(pbrCandidates) { cand in
                            let selected = stageEnv.isActivePBRTryOn(id: cand.id)
                            Button {
                                if let maps = cand.maps {
                                    stageEnv.setActivePBRTryOn(id: cand.id, title: cand.title, maps: maps)
                                    shadingMode = .shaded
                                    onToast(TroveL10n.f("spatial.lookdev.toast.pbr_equipped", fallback: "已将「%@」设为 3D 模型试穿材质", cand.title), .success)
                                }
                            } label: {
                                HStack {
                                    Image(systemName: selected ? "checkmark.circle.fill" : "circle.hexagongrid")
                                        .foregroundStyle(selected ? .green : .cyan)
                                    Text(cand.title).font(.caption).lineLimit(1)
                                    Spacer()
                                    Text(cand.subtitle).font(.caption2).foregroundStyle(.secondary)
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(selected ? Color.cyan.opacity(0.15) : Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 6))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(maxHeight: 120)
            }

            Divider()

            HStack {
                Text(TroveL10n.t("spatial.lookdev.hdri_section", fallback: "HDRI 环境光 (IBL)"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if stageEnv.activeHDRIPath != nil {
                    Button(TroveL10n.t("spatial.lookdev.restore_studio_ibl", fallback: "恢复影棚光")) {
                        stageEnv.clearActiveHDRI()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
            }

            if hdriCandidates.isEmpty {
                Text(TroveL10n.t("spatial.lookdev.hdri_empty", fallback: "当前库未发现 .hdr / .exr 环境贴图"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else {
                ScrollView {
                    VStack(spacing: 4) {
                        ForEach(hdriCandidates) { cand in
                            let selected = stageEnv.isActiveHDRI(path: cand.path)
                            Button {
                                stageEnv.setActiveHDRI(path: cand.path, title: cand.title)
                                onToast(TroveL10n.t("spatial.hdri.toast.set_env", fallback: "已设为 3D 舞台环境光 (IBL)"), .success)
                            } label: {
                                HStack {
                                    Image(systemName: selected ? "checkmark.circle.fill" : "globe.americas")
                                        .foregroundStyle(selected ? .green : .orange)
                                    Text(cand.title).font(.caption).lineLimit(1)
                                    Spacer()
                                    Text(cand.subtitle).font(.caption2.monospaced()).foregroundStyle(.secondary)
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(selected ? Color.orange.opacity(0.15) : Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 6))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(maxHeight: 110)
            }
        }
        .padding(14)
        .frame(width: 330)
    }

    private func loadLookDevLibrary() {
        guard let lib = libHandle else { return }
        isLoadingLookDev = true
        let filter = vaultFilter
        Task.detached(priority: .userInitiated) {
            let res = Spatial3DMaterialStageView.scanLibraryLookDevCandidatesOffThread(lib: lib, vaultFilter: filter)
            await MainActor.run {
                pbrCandidates = res.pbr
                hdriCandidates = res.hdri
                isLoadingLookDev = false
            }
        }
    }
}
