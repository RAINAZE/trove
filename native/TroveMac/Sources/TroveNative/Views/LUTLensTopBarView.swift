import AppKit
import Foundation
import Metal
import SwiftUI
import UniformTypeIdentifiers

// MARK: - LUT Filter Wall ObservableObject State

enum LUTReferenceSource: Equatable, Sendable {
    case builtInColorChart
    case libraryItem(itemId: String, path: String, name: String)
    case customFile(path: String, name: String)

    var displayLabel: String {
        switch self {
        case .builtInColorChart:
            return TroveL10n.t("lut.ref.builtin_chart", fallback: "内置 24 色卡")
        case .libraryItem(_, _, let name):
            return name.isEmpty ? TroveL10n.t("lut.ref.library_image", fallback: "库内参考图") : name
        case .customFile(_, let name):
            return name.isEmpty ? TroveL10n.t("lut.ref.custom_image", fallback: "自选参考图") : name
        }
    }

    var filePath: String? {
        switch self {
        case .builtInColorChart: return nil
        case .libraryItem(_, let p, _): return p
        case .customFile(let p, _): return p
        }
    }
}

/// Observable state backing the Phase 3 `.lutFilterWall` Workspace Lens.
/// Owns a lazily created `LutWallRenderer` whose GPU textures drop to `0 B` immediately via `releaseAll()`
/// whenever the user leaves `.lutFilterWall`.
@MainActor
final class LUTLensState: ObservableObject {
    /// Floating-point HDRI formats excluded from 8-bit SDR LUT reference image pipeline.
    nonisolated static let excludedHDRReferenceExtensions: Set<String> = ["hdr", "exr"]

    nonisolated static func isSupported8BitReferenceExtension(_ ext: String) -> Bool {
        let norm = AssetTaxonomy.normalizeExt(ext)
        guard !norm.isEmpty else { return false }
        if excludedHDRReferenceExtensions.contains(norm) { return false }
        return AssetTaxonomy.imageExts.contains(norm)
    }

    @Published var referenceSource: LUTReferenceSource = .builtInColorChart {
        didSet {
            guard oldValue != referenceSource else { return }
            if case .libraryItem(let itemId, _, _) = referenceSource {
                if linkedLensState?.lutReferenceItemId != itemId {
                    linkedLensState?.lutReferenceItemId = itemId
                }
            } else if linkedLensState?.lutReferenceItemId != nil {
                linkedLensState?.lutReferenceItemId = nil
            }
            persistReferenceIfNeeded()
            syncReferenceToRenderer()
            generation &+= 1
            onRenderParamsChanged?()
        }
    }
    @Published var intensity: Double = 1.0 {
        didSet {
            guard abs(oldValue - intensity) >= 0.005 else { return }
            if !suppressBypassStateMutation {
                if intensity > 0.005 {
                    if isBypassed { isBypassed = false }
                    preBypassIntensity = intensity
                    persistIntensityIfNeeded(intensity)
                }
            }
            generation &+= 1
            onRenderParamsChanged?()
        }
    }
    @Published private(set) var isBypassed: Bool = false
    @Published private(set) var generation: UInt64 = 1

    var shouldPersistPreferences: Bool = true
    var activeLibraryKey: String = ""
    var onRenderParamsChanged: (() -> Void)?
    weak var linkedLensState: WorkspaceLensState? = nil
    private var renderer: LutWallRenderer? = nil
    private var referenceScanTask: Task<Void, Never>? = nil
    private var preBypassIntensity: Double = 1.0
    private var suppressBypassStateMutation: Bool = false
    private var suppressPersistence: Bool = false
    private var restoredLibraryKey: String? = nil

    private static let intensityDefaultsKey = "trove.lutLens.intensity"
    private static let referenceByLibDefaultsKey = "trove.lutLens.referenceByLib"

    init() {
        let ud = UserDefaults.standard
        if ud.object(forKey: Self.intensityDefaultsKey) != nil {
            let saved = max(0.0, min(1.0, ud.double(forKey: Self.intensityDefaultsKey)))
            self.intensity = saved
            self.preBypassIntensity = saved > 0.005 ? saved : 1.0
        }
    }

    func toggleBypass() {
        suppressBypassStateMutation = true
        defer { suppressBypassStateMutation = false }
        if isBypassed {
            isBypassed = false
            intensity = preBypassIntensity > 0.005 ? preBypassIntensity : 1.0
        } else {
            if intensity > 0.005 {
                preBypassIntensity = intensity
            }
            isBypassed = true
            intensity = 0.0
        }
    }

    /// Restores persisted intensity and per-library reference image when entering the LUT Filter Wall.
    func restorePersistedPreferencesIfNeeded(from appState: AppState) {
        shouldPersistPreferences = appState.shouldPersistUserPreferences
        linkedLensState = appState.lensState
        let libKey = appState.libraryPath.trimmingCharacters(in: .whitespacesAndNewlines)
        activeLibraryKey = libKey
        guard restoredLibraryKey != libKey else { return }
        restoredLibraryKey = libKey

        let ud = UserDefaults.standard
        suppressPersistence = true
        suppressBypassStateMutation = true
        defer {
            suppressPersistence = false
            suppressBypassStateMutation = false
        }

        if ud.object(forKey: Self.intensityDefaultsKey) != nil {
            let saved = max(0.0, min(1.0, ud.double(forKey: Self.intensityDefaultsKey)))
            preBypassIntensity = saved > 0.005 ? saved : 1.0
            isBypassed = false
            intensity = saved
        }

        guard !libKey.isEmpty,
              let map = ud.dictionary(forKey: Self.referenceByLibDefaultsKey) as? [String: [String: String]],
              let entry = map[libKey],
              let kind = entry["kind"]
        else { return }

        switch kind {
        case "library":
            if let itemId = entry["itemId"], !itemId.isEmpty,
               let lib = appState.libHandle,
               let idx = appState.itemIndex(forItemId: itemId),
               let path = Self.safeReferencePath(lib: lib, itemIdx: idx)
            {
                let name = lib.itemBrief(itemIdx: idx)?.name ?? entry["name"] ?? ""
                referenceSource = .libraryItem(itemId: itemId, path: path, name: name)
            }
        case "custom":
            if let path = entry["path"], !path.isEmpty,
               !ICloudPlatformService.isDataless(path: path),
               FileManager.default.fileExists(atPath: path)
            {
                let name = entry["name"] ?? URL(fileURLWithPath: path).lastPathComponent
                referenceSource = .customFile(path: path, name: name)
            }
        default:
            break
        }
    }

    private func persistIntensityIfNeeded(_ value: Double) {
        guard shouldPersistPreferences, !suppressPersistence else { return }
        UserDefaults.standard.set(max(0.0, min(1.0, value)), forKey: Self.intensityDefaultsKey)
    }

    private func persistReferenceIfNeeded() {
        guard shouldPersistPreferences, !suppressPersistence, !activeLibraryKey.isEmpty else { return }
        let ud = UserDefaults.standard
        var map = (ud.dictionary(forKey: Self.referenceByLibDefaultsKey) as? [String: [String: String]]) ?? [:]
        switch referenceSource {
        case .builtInColorChart:
            map.removeValue(forKey: activeLibraryKey)
        case .libraryItem(let itemId, _, let name):
            map[activeLibraryKey] = ["kind": "library", "itemId": itemId, "name": name]
        case .customFile(let path, let name):
            map[activeLibraryKey] = ["kind": "custom", "path": path, "name": name]
        }
        ud.set(map, forKey: Self.referenceByLibDefaultsKey)
    }

    /// Returns the active `LutWallRenderer` if already created, without allocating GPU resources eagerly.
    var existingRenderer: LutWallRenderer? {
        renderer
    }

    func ensureRenderer(device: MTLDevice) -> LutWallRenderer {
        if let existing = renderer {
            return existing
        }
        let created = LutWallRenderer(device: device)
        renderer = created
        if let path = referenceSource.filePath {
            created.setReferenceImageAsync(atPath: path) { [weak self] _ in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.generation &+= 1
                    self.onRenderParamsChanged?()
                }
            }
        }
        return created
    }

    var currentGpuBytes: Int {
        renderer?.currentGpuBytes ?? 0
    }

    /// Immediately frees every cached LUT 3D/2D texture & shared reference texture (`0 B` VRAM).
    func releaseAll() {
        referenceScanTask?.cancel()
        referenceScanTask = nil
        renderer?.releaseAll()
        renderer = nil
    }

    func resetToBuiltInChart() {
        referenceScanTask?.cancel()
        referenceScanTask = nil
        linkedLensState?.lutReferenceItemId = nil
        restoredLibraryKey = nil
        suppressPersistence = true
        referenceSource = .builtInColorChart
        suppressPersistence = false
    }

    func resetToBuiltInChartUserAction() {
        referenceScanTask?.cancel()
        referenceScanTask = nil
        linkedLensState?.lutReferenceItemId = nil
        referenceSource = .builtInColorChart
    }

    private nonisolated static func safeReferencePath(lib: TroveLibraryHandle, itemIdx idx: UInt32) -> String? {
        if let orig = lib.originalPath(itemIdx: idx), !orig.isEmpty,
           !ICloudPlatformService.isDataless(path: orig),
           FileManager.default.fileExists(atPath: orig)
        {
            return orig
        }
        if let thumb = lib.thumbPath(itemIdx: idx), !thumb.isEmpty,
           !ICloudPlatformService.isDataless(path: thumb),
           FileManager.default.fileExists(atPath: thumb)
        {
            return thumb
        }
        return nil
    }

    func applySelectedLibraryImage(from appState: AppState) {
        guard let lib = appState.libHandle else { return }
        linkedLensState = appState.lensState

        let primaryIdx = appState.primarySelectedIndex
        var activeQueryIndices: [UInt32] = []
        if let qh = appState.queryHandle {
            let limit = min(qh.total, 64)
            activeQueryIndices.reserveCapacity(limit)
            for r in 0..<limit {
                if let idx = qh.itemIdx(at: r) {
                    activeQueryIndices.append(idx)
                }
            }
        }

        referenceScanTask?.cancel()
        referenceScanTask = Task.detached(priority: .userInitiated) { [weak self, weak appState] in
            var selectedWasHDRI = false

            func tryCandidate(_ idx: UInt32) -> (itemId: String, name: String, path: String)? {
                guard let b = lib.itemBrief(itemIdx: idx),
                      b.isDeleted != true,
                      Self.isSupported8BitReferenceExtension(b.ext),
                      let path = Self.safeReferencePath(lib: lib, itemIdx: idx)
                else { return nil }
                return (b.id, b.name, path)
            }

            let found: (itemId: String, name: String, path: String)? = {
                // 1. Prefer currently selected 8-bit image asset if any
                if let primary = primaryIdx,
                   let b = lib.itemBrief(itemIdx: primary),
                   b.isDeleted != true
                {
                    let norm = AssetTaxonomy.normalizeExt(b.ext)
                    if Self.excludedHDRReferenceExtensions.contains(norm) {
                        selectedWasHDRI = true
                    } else if Self.isSupported8BitReferenceExtension(norm),
                              let path = Self.safeReferencePath(lib: lib, itemIdx: primary)
                    {
                        return (b.id, b.name, path)
                    }
                }
                if Task.isCancelled { return nil }

                // 2. Scan active query candidates captured on MainActor
                for idx in activeQueryIndices {
                    if Task.isCancelled { return nil }
                    if let hit = tryCandidate(idx) {
                        return hit
                    }
                }
                if Task.isCancelled { return nil }

                // 3. Fast indexed Rust FFI lookup for 2D visual images (avoids scanning thousands of items)
                if let visualQ = lib.runQueryV2(q: "domain:visual_image", sort: "btime_desc") {
                    let cap = min(visualQ.total, 64)
                    for r in 0..<cap {
                        if Task.isCancelled { return nil }
                        if let idx = visualQ.itemIdx(at: r), let hit = tryCandidate(idx) {
                            return hit
                        }
                    }
                }
                if Task.isCancelled { return nil }

                // 4. Off-main fallback scan (head + tail + strided sample)
                let totalItems = lib.itemCount
                if totalItems > 0 {
                    let headCount = min(totalItems, 1024)
                    for raw in 0..<headCount {
                        if Task.isCancelled { return nil }
                        if let hit = tryCandidate(UInt32(raw)) { return hit }
                    }
                    if totalItems > headCount {
                        let tailStart = max(headCount, totalItems - 1024)
                        for raw in stride(from: totalItems - 1, through: tailStart, by: -1) {
                            if Task.isCancelled { return nil }
                            if let hit = tryCandidate(UInt32(raw)) { return hit }
                        }
                        if tailStart > headCount {
                            let step = max(1, (tailStart - headCount) / 1024)
                            var raw = headCount
                            while raw < tailStart {
                                if Task.isCancelled { return nil }
                                if let hit = tryCandidate(UInt32(raw)) { return hit }
                                raw += step
                            }
                        }
                    }
                }
                return nil
            }()

            let wasHDRI = selectedWasHDRI
            await MainActor.run { [weak self, weak appState] in
                guard let self, let appState, !Task.isCancelled, appState.libHandle === lib else { return }
                self.referenceScanTask = nil
                guard let found else {
                    if wasHDRI {
                        appState.showToast(
                            TroveL10n.t(
                                "lut.toast.hdr_ref_unsupported",
                                fallback: "HDR / EXR 浮点全景图不支持作为 8-bit LUT 测试底图，请选择常规 2D 图片"
                            ),
                            severity: .warning
                        )
                    } else {
                        appState.showToast(
                            TroveL10n.t(
                                "lut.toast.no_ref_image",
                                fallback: "未找到可用作测试底图的图片素材，请先在库中选中一张图片或从本地选取"
                            ),
                            severity: .info
                        )
                    }
                    return
                }
                appState.lensState.lutReferenceItemId = found.itemId
                self.referenceSource = .libraryItem(itemId: found.itemId, path: found.path, name: found.name)
            }
        }
    }

    func setCustomReferenceURL(_ url: URL) {
        referenceScanTask?.cancel()
        referenceScanTask = nil
        linkedLensState?.lutReferenceItemId = nil
        referenceSource = .customFile(path: url.path, name: url.lastPathComponent)
    }

    private func syncReferenceToRenderer() {
        guard let renderer else { return }
        if let path = referenceSource.filePath {
            renderer.setReferenceImageAsync(atPath: path) { [weak self] _ in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.generation &+= 1
                    self.onRenderParamsChanged?()
                }
            }
        } else {
            renderer.resetReferenceToBuiltIn()
        }
    }
}

// MARK: - Layer-2 Contextual LUT Filter Wall Top Bar (<= 2 Glass Layers)

struct LUTLensTopBarView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var lutLens: LUTLensState
    @ObservedObject var lensState: WorkspaceLensState
    let maxWidth: CGFloat

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "camera.filters")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(.orange)
                .fixedSize()

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    if maxWidth >= 560 {
                        Text(TroveL10n.t("lens.lut_wall", fallback: "LUT 滤镜墙"))
                            .font(.system(size: 12, weight: .semibold))
                            .lineLimit(1)
                            .fixedSize()

                        Divider().frame(height: 16)
                    }

                    // Reference Test Image Switcher
                    Menu {
                        Button {
                            appState.lensState.lutReferenceItemId = nil
                            lutLens.resetToBuiltInChartUserAction()
                        } label: {
                            HStack {
                                Label(
                                    TroveL10n.t("lut.ref.builtin_chart", fallback: "内置 24 色卡"),
                                    systemImage: "checkerboard.rectangle"
                                )
                                if case .builtInColorChart = lutLens.referenceSource {
                                    Spacer()
                                    Image(systemName: "checkmark")
                                }
                            }
                        }

                        Button {
                            lutLens.applySelectedLibraryImage(from: appState)
                        } label: {
                            Label(
                                TroveL10n.t("lut.ref.use_library_image", fallback: "使用选中 / 库内参考图"),
                                systemImage: "photo.on.rectangle"
                            )
                        }

                        Button {
                            pickLocalReferenceImage()
                        } label: {
                            Label(
                                TroveL10n.t("lut.ref.pick_local", fallback: "选取本地测试参考图…"),
                                systemImage: "folder"
                            )
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "photo")
                                .font(.system(size: 10.5, weight: .medium))
                            Text(lutLens.referenceSource.displayLabel)
                                .font(.caption.weight(.medium))
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .frame(maxWidth: maxWidth < 560 ? 96 : 140, alignment: .leading)
                            Image(systemName: "chevron.down")
                                .font(.system(size: 7.5, weight: .semibold))
                                .foregroundStyle(.tertiary)
                        }
                        .foregroundStyle(Color.primary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3.5)
                        .background(TroveGlassTokens.recessedWellFill, in: Capsule())
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()

                    Divider().frame(height: 16)

                    // 1-click Before/After Bypass Toggle
                    Button {
                        lutLens.toggleBypass()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: lutLens.isBypassed ? "eye.slash" : "circle.lefthalf.filled")
                                .font(.system(size: 10.5, weight: .semibold))
                            Text(
                                lutLens.isBypassed
                                    ? TroveL10n.t("lut.control.bypass_original", fallback: "原图")
                                    : TroveL10n.t("lut.control.bypass_compare", fallback: "原图对比")
                            )
                            .font(.caption2.weight(lutLens.isBypassed ? .semibold : .medium))
                            .lineLimit(1)
                        }
                        .foregroundStyle(lutLens.isBypassed ? Color.orange : Color.primary.opacity(0.86))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3.5)
                        .background(
                            lutLens.isBypassed ? Color.orange.opacity(0.18) : TroveGlassTokens.controlSurfaceFill,
                            in: Capsule()
                        )
                        .overlay(
                            Capsule()
                                .strokeBorder(
                                    lutLens.isBypassed ? Color.orange.opacity(0.45) : TroveGlassTokens.specularBorder,
                                    lineWidth: 0.6
                                )
                        )
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                    .help(TroveL10n.t("lut.control.bypass_help", fallback: "一键切换 LUT 滤镜前/后原图对比"))
                    .accessibilityLabel(TroveL10n.t("lut.control.bypass_compare", fallback: "原图对比"))

                    // Intensity 0..100% Slider
                    HStack(spacing: 5) {
                        Text(TroveL10n.t("lut.control.intensity", fallback: "强度"))
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                        Slider(value: $lutLens.intensity, in: 0...1)
                            .controlSize(.mini)
                            .frame(width: maxWidth < 560 ? 68 : 96)
                        Text("\(Int((lutLens.intensity * 100).rounded()))%")
                            .font(.caption2.monospacedDigit().weight(.semibold))
                            .foregroundStyle(lutLens.isBypassed ? Color.secondary : Color.orange)
                            .frame(width: 34, alignment: .trailing)
                    }
                    .fixedSize()
                }
                .padding(.vertical, 1)
            }
            .frame(minWidth: 0, maxWidth: .infinity)

            TroveGlassPillButton(
                title: maxWidth < 520
                    ? TroveL10n.t("lens.back_to_mixed", fallback: "混排")
                    : TroveL10n.t("lens.return_mixed", fallback: "返回混排墙"),
                style: .subtle,
                compact: true
            ) {
                lutLens.releaseAll()
                appState.setWorkspaceLens(.mixedWall)
            }
            .fixedSize()
        }
        .padding(.horizontal, 10)
        .frame(height: TroveGlassTokens.toolbarPillHeight)
        .frame(maxWidth: maxWidth)
        .troveGlassCapsule(interactive: true)
        .onAppear {
            lutLens.restorePersistedPreferencesIfNeeded(from: appState)
        }
        .troveOnChange(of: appState.libraryPath) { _, _ in
            lutLens.restorePersistedPreferencesIfNeeded(from: appState)
        }
        .onDisappear {
            if lensState.resolvedLens != .lutFilterWall {
                lutLens.releaseAll()
            }
        }
    }

    private func pickLocalReferenceImage() {
        TroveFilePanel.beginChooseFile(
            title: TroveL10n.t("lut.panel.pick_wall_ref", fallback: "选择 LUT 滤镜墙共享测试参考图"),
            allowedContentTypes: [.png, .jpeg, .tiff, .heic, .bmp, .gif, .webP, .image]
        ) { url in
            if ICloudPlatformService.isDataless(path: url.path) {
                appState.showToast(
                    TroveL10n.t("icloud.dataless.stub_notice", fallback: "所选文件仅存储在 iCloud 云端，请先下载后再使用"),
                    severity: .warning
                )
                return
            }
            let ext = AssetTaxonomy.normalizeExt(url.pathExtension)
            if LUTLensState.excludedHDRReferenceExtensions.contains(ext) {
                appState.showToast(
                    TroveL10n.t(
                        "lut.toast.hdr_ref_unsupported",
                        fallback: "HDR / EXR 浮点全景图不支持作为 8-bit LUT 测试底图，请选择常规 2D 图片"
                    ),
                    severity: .warning
                )
                return
            }
            appState.lensState.lutReferenceItemId = nil
            lutLens.linkedLensState = appState.lensState
            lutLens.setCustomReferenceURL(url)
        }
    }
}
