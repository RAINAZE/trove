import AppKit
import AVFoundation
import Foundation
import SwiftUI
import UniformTypeIdentifiers

// MARK: - 1. Composition & Safe-Area Guides Overlay

enum VideoCompositionGuide: String, CaseIterable, Identifiable, Sendable {
    case none = "none"
    case ruleOfThirds = "rule_of_thirds"
    case centerCrosshair = "center_crosshair"
    case vertical9x16 = "vertical_9_16"
    case social9x16SafeZone = "social_9_16_safe"
    case cinema239 = "cinema_239"
    case portrait4x5 = "portrait_4_5"
    case square1x1 = "square_1_1"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .none: return TroveL10n.t("video.guide.none", fallback: "无参考线")
        case .ruleOfThirds: return TroveL10n.t("video.guide.thirds", fallback: "三分构图线")
        case .centerCrosshair: return TroveL10n.t("video.guide.crosshair", fallback: "中心十字准星")
        case .vertical9x16: return TroveL10n.t("video.guide.crop_9_16", fallback: "9:16 竖屏裁切")
        case .social9x16SafeZone: return TroveL10n.t("video.guide.social_9_16", fallback: "9:16 短视频安全区")
        case .cinema239: return TroveL10n.t("video.guide.crop_239", fallback: "2.39:1 变形宽银幕")
        case .portrait4x5: return TroveL10n.t("video.guide.crop_4_5", fallback: "4:5 社媒竖图")
        case .square1x1: return TroveL10n.t("video.guide.crop_1_1", fallback: "1:1 方形裁切")
        }
    }

    var next: VideoCompositionGuide {
        let all = Self.allCases
        guard let idx = all.firstIndex(of: self) else { return .none }
        return all[(idx + 1) % all.count]
    }
}

/// Non-interactive vector overlay rendering composition grids, aspect crop masks, and social safe zones.
struct VideoCompositionGuidesOverlay: View {
    let guide: VideoCompositionGuide
    let mediaAspect: CGFloat

    var body: some View {
        if guide != .none {
            GeometryReader { geo in
                let vp = geo.size
                let fitRect = Self.aspectFitRect(aspect: max(0.2, min(5.0, mediaAspect)), in: vp)
                Canvas { ctx, _ in
                    switch guide {
                    case .none:
                        break
                    case .ruleOfThirds:
                        drawRuleOfThirds(ctx: &ctx, rect: fitRect)
                    case .centerCrosshair:
                        drawCenterCrosshair(ctx: &ctx, rect: fitRect)
                    case .vertical9x16:
                        drawAspectMask(ctx: &ctx, mediaRect: fitRect, targetAspect: 9.0 / 16.0, label: "9:16")
                    case .social9x16SafeZone:
                        let crop = drawAspectMask(ctx: &ctx, mediaRect: fitRect, targetAspect: 9.0 / 16.0, label: "9:16 SAFE")
                        drawSocialSafeZone(ctx: &ctx, rect: crop)
                    case .cinema239:
                        drawAspectMask(ctx: &ctx, mediaRect: fitRect, targetAspect: 2.39, label: "2.39:1")
                    case .portrait4x5:
                        drawAspectMask(ctx: &ctx, mediaRect: fitRect, targetAspect: 4.0 / 5.0, label: "4:5")
                    case .square1x1:
                        drawAspectMask(ctx: &ctx, mediaRect: fitRect, targetAspect: 1.0, label: "1:1")
                    }
                }
            }
            .allowsHitTesting(false)
        }
    }

    private static func aspectFitRect(aspect: CGFloat, in container: CGSize) -> CGRect {
        guard container.width > 1, container.height > 1 else { return .zero }
        let vpAspect = container.width / container.height
        if aspect > vpAspect {
            let h = container.width / aspect
            return CGRect(x: 0, y: (container.height - h) * 0.5, width: container.width, height: h)
        } else {
            let w = container.height * aspect
            return CGRect(x: (container.width - w) * 0.5, y: 0, width: w, height: container.height)
        }
    }

    private func drawRuleOfThirds(ctx: inout GraphicsContext, rect: CGRect) {
        var path = Path()
        for i in 1...2 {
            let x = rect.minX + rect.width * CGFloat(i) / 3.0
            let y = rect.minY + rect.height * CGFloat(i) / 3.0
            path.move(to: CGPoint(x: x, y: rect.minY))
            path.addLine(to: CGPoint(x: x, y: rect.maxY))
            path.move(to: CGPoint(x: rect.minX, y: y))
            path.addLine(to: CGPoint(x: rect.maxX, y: y))
        }
        ctx.stroke(path, with: .color(.black.opacity(0.45)), lineWidth: 2.0)
        ctx.stroke(path, with: .color(.white.opacity(0.68)), lineWidth: 0.9)
    }

    private func drawCenterCrosshair(ctx: inout GraphicsContext, rect: CGRect) {
        let cx = rect.midX
        let cy = rect.midY
        let arm: CGFloat = min(rect.width, rect.height) * 0.08
        var path = Path()
        path.move(to: CGPoint(x: cx - arm, y: cy))
        path.addLine(to: CGPoint(x: cx + arm, y: cy))
        path.move(to: CGPoint(x: cx, y: cy - arm))
        path.addLine(to: CGPoint(x: cx, y: cy + arm))
        // Action safe (90%) & title safe (80%) subtle frames
        let actionSafe = rect.insetBy(dx: rect.width * 0.05, dy: rect.height * 0.05)
        ctx.stroke(Path(actionSafe), with: .color(.white.opacity(0.32)), style: StrokeStyle(lineWidth: 0.8, dash: [5, 4]))
        ctx.stroke(path, with: .color(.black.opacity(0.55)), lineWidth: 2.4)
        ctx.stroke(path, with: .color(.white.opacity(0.88)), lineWidth: 1.0)
    }

    @discardableResult
    private func drawAspectMask(
        ctx: inout GraphicsContext,
        mediaRect: CGRect,
        targetAspect: CGFloat,
        label: String
    ) -> CGRect {
        let mAspect = mediaRect.width / max(1, mediaRect.height)
        let cropRect: CGRect
        if targetAspect > mAspect {
            let h = mediaRect.width / targetAspect
            cropRect = CGRect(x: mediaRect.minX, y: mediaRect.midY - h * 0.5, width: mediaRect.width, height: h)
        } else {
            let w = mediaRect.height * targetAspect
            cropRect = CGRect(x: mediaRect.midX - w * 0.5, y: mediaRect.minY, width: w, height: mediaRect.height)
        }

        // Matte exterior of target crop ratio
        var outer = Path(mediaRect)
        outer.addRect(cropRect)
        ctx.fill(outer, with: .color(.black.opacity(0.56)), style: FillStyle(eoFill: true))
        ctx.stroke(Path(cropRect), with: .color(.white.opacity(0.82)), lineWidth: 1.0)

        let text = Text(label)
            .font(.system(size: 10, weight: .bold, design: .monospaced))
            .foregroundColor(.white.opacity(0.85))
        ctx.draw(text, at: CGPoint(x: cropRect.minX + 26, y: cropRect.minY + 12))
        return cropRect
    }

    private func drawSocialSafeZone(ctx: inout GraphicsContext, rect: CGRect) {
        // Standard Shorts / TikTok / Reels UI danger margins: top 13%, bottom 22%, right 16%
        let topH = rect.height * 0.13
        let bottomH = rect.height * 0.22
        let rightW = rect.width * 0.16

        let topDanger = CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: topH)
        let bottomDanger = CGRect(x: rect.minX, y: rect.maxY - bottomH, width: rect.width, height: bottomH)
        let rightDanger = CGRect(
            x: rect.maxX - rightW,
            y: rect.minY + topH,
            width: rightW,
            height: max(0, rect.height - topH - bottomH)
        )
        let dangerFill = Color.red.opacity(0.18)
        ctx.fill(Path(topDanger), with: .color(dangerFill))
        ctx.fill(Path(bottomDanger), with: .color(dangerFill))
        ctx.fill(Path(rightDanger), with: .color(dangerFill))

        let safeRect = CGRect(
            x: rect.minX + 6,
            y: rect.minY + topH,
            width: max(8, rect.width - rightW - 10),
            height: max(8, rect.height - topH - bottomH)
        )
        ctx.stroke(
            Path(safeRect),
            with: .color(.green.opacity(0.82)),
            style: StrokeStyle(lineWidth: 1.1, dash: [5, 3])
        )
    }
}

// MARK: - 2. Six Built-In Camera Log -> Rec.709 Analytic 3D LUTs & Library LUT Picker

enum BuiltInCameraLogCurve: String, CaseIterable, Identifiable, Sendable {
    case appleLog = "apple_log"
    case sLog3 = "slog3"
    case cLog3 = "clog3"
    case vLog = "vlog"
    case fLog2 = "flog2"
    case logC4 = "logc4"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .appleLog: return "Apple Log → Rec.709"
        case .sLog3: return "Sony S-Log3 → Rec.709"
        case .cLog3: return "Canon C-Log3 → Rec.709"
        case .vLog: return "Panasonic V-Log → Rec.709"
        case .fLog2: return "Fujifilm F-Log2 → Rec.709"
        case .logC4: return "ARRI LogC4 → Rec.709"
        }
    }

    /// Generates an analytic 17³ Log-to-Rec.709 preview LUT tuned to each camera's black toe, mid-grey pivot, and saturation roll-off.
    func makeLUT() -> CubeLUT3DData {
        let params: (blackLift: Float, whiteClip: Float, gammaPow: Float, sBlend: Float, sat: Float)
        switch self {
        case .appleLog:
            params = (0.065, 0.94, 0.92, 0.72, 1.22)
        case .sLog3:
            params = (0.095, 0.90, 0.88, 0.82, 1.28)
        case .cLog3:
            params = (0.075, 0.92, 0.94, 0.74, 1.20)
        case .vLog:
            params = (0.125, 0.89, 0.86, 0.80, 1.26)
        case .fLog2:
            params = (0.092, 0.91, 0.90, 0.78, 1.24)
        case .logC4:
            params = (0.088, 0.93, 0.85, 0.84, 1.25)
        }
        return CubeLUT3DData.makeAnalyticLogCurve(
            title: title,
            blackLift: params.blackLift,
            whiteClip: params.whiteClip,
            gammaPow: params.gammaPow,
            sBlend: params.sBlend,
            saturation: params.sat
        )
    }

    static func detect(fromProfile raw: String?) -> BuiltInCameraLogCurve? {
        guard let low = raw?.lowercased(), !low.isEmpty else { return nil }
        if low.contains("apple") { return .appleLog }
        if low.contains("s-log") || low.contains("slog") { return .sLog3 }
        if low.contains("c-log") || low.contains("clog") { return .cLog3 }
        if low.contains("v-log") || low.contains("vlog") { return .vLog }
        if low.contains("f-log") || low.contains("flog") { return .fLog2 }
        if low.contains("logc") || low.contains("arri") { return .logC4 }
        return nil
    }
}

struct LibraryLUTEntry: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let ext: String
    let path: String
}

struct VideoLUTPickerPopoverView: View {
    let libHandle: TroveLibraryHandle?
    let detectedLogProfile: String?
    @Binding var mountedLUT: CubeLUT3DData?
    @Binding var lutEnabled: Bool
    @Binding var lutIntensity: Double
    @Binding var lutSplitEnabled: Bool
    @Binding var lutSplitPosition: Double
    let onBrowseCustomLUT: () -> Void
    let onToast: (String, ToastSeverity) -> Void

    @ViewState private var libraryLUTs: [LibraryLUTEntry] = []
    @ViewState private var isLoadingLibraryLUTs: Bool = false
    @ViewState private var searchText: String = ""

    private var filteredLibraryLUTs: [LibraryLUTEntry] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return libraryLUTs }
        return libraryLUTs.filter { $0.name.lowercased().contains(q) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label(TroveL10n.t("video.lut.picker_title", fallback: "3D LUT / Log 还原"), systemImage: "camera.filters")
                    .font(.callout.weight(.semibold))
                Spacer()
                if mountedLUT != nil {
                    Button(TroveL10n.t("video.lut.unload", fallback: "卸载")) {
                        mountedLUT = nil
                        lutEnabled = false
                        lutSplitEnabled = false
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }

            // Intensity + Before/After Split-Wipe Controls when a LUT is mounted
            if let active = mountedLUT {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Toggle(isOn: $lutEnabled) {
                            Text(active.title)
                                .font(.caption.weight(.semibold))
                                .lineLimit(1)
                        }
                        .toggleStyle(.checkbox)
                        Spacer()
                        Text("\(Int((lutIntensity * 100).rounded()))%")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Slider(value: $lutIntensity, in: 0.0...1.0)
                        .controlSize(.small)
                        .disabled(!lutEnabled)

                    HStack(spacing: 8) {
                        Toggle(
                            TroveL10n.t("video.lut.split_wipe", fallback: "前后对比卷帘"),
                            isOn: $lutSplitEnabled
                        )
                        .toggleStyle(.checkbox)
                        .font(.caption2)
                        .disabled(!lutEnabled)

                        if lutSplitEnabled && lutEnabled {
                            Slider(value: $lutSplitPosition, in: 0.05...0.95)
                                .controlSize(.small)
                        }
                    }

                    Text(TroveL10n.t("video.lut.bypass_hint", fallback: "按 \\ 键可随时一键切换原片对比 (Bypass)"))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
                .padding(8)
                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
            }

            Divider()

            // Built-in 6 Camera Log Curves
            Text(TroveL10n.t("video.lut.builtin_cameras", fallback: "内置电影机 Log 曲线"))
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)

            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 5) {
                let detected = BuiltInCameraLogCurve.detect(fromProfile: detectedLogProfile)
                ForEach(BuiltInCameraLogCurve.allCases) { curve in
                    let isSelected = (mountedLUT?.title == curve.title)
                    let isRecommended = (detected == curve)
                    Button {
                        mountedLUT = curve.makeLUT()
                        lutEnabled = true
                    } label: {
                        HStack(spacing: 4) {
                            if isSelected {
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.caption2)
                                    .foregroundStyle(.orange)
                            } else if isRecommended {
                                Image(systemName: "sparkles")
                                    .font(.caption2)
                                    .foregroundStyle(Color.accentColor)
                            }
                            Text(curve.title.replacingOccurrences(of: " → Rec.709", with: ""))
                                .font(.caption2.weight(isSelected ? .semibold : .medium))
                                .lineLimit(1)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(
                            isSelected ? Color.orange.opacity(0.18) : Color.primary.opacity(0.06),
                            in: RoundedRectangle(cornerRadius: 6)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .strokeBorder(isSelected ? Color.orange.opacity(0.55) : Color.clear, lineWidth: 0.75)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }

            Divider()

            // Library LUTs (.cube / .3dl / .look)
            HStack {
                Text(TroveL10n.t("video.lut.library_section", fallback: "资源库中的 3D LUT"))
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if isLoadingLibraryLUTs {
                    ProgressView().controlSize(.mini)
                }
                Button {
                    onBrowseCustomLUT()
                } label: {
                    Label(TroveL10n.t("video.lut.browse_disk", fallback: "本地浏览…"), systemImage: "folder")
                        .font(.caption2.weight(.medium))
                }
                .buttonStyle(.borderless)
            }

            if libraryLUTs.count > 6 {
                TextField(TroveL10n.t("video.lut.search_placeholder", fallback: "筛选库内 LUT…"), text: $searchText)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
            }

            if filteredLibraryLUTs.isEmpty {
                Text(
                    isLoadingLibraryLUTs
                        ? TroveL10n.t("video.lut.loading", fallback: "正在检索库内 LUT…")
                        : TroveL10n.t("video.lut.empty", fallback: "当前资源库暂无 .cube / .3dl / .look 文件")
                )
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .padding(.vertical, 6)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(filteredLibraryLUTs.prefix(40)) { entry in
                            let isSelected = (mountedLUT?.title == entry.name)
                            Button {
                                mountLibraryLUT(entry)
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: isSelected ? "checkmark.circle.fill" : "cube.fill")
                                        .font(.caption2)
                                        .foregroundStyle(isSelected ? .orange : .secondary)
                                    Text(entry.name)
                                        .font(.caption)
                                        .lineLimit(1)
                                    Spacer()
                                    Text(entry.ext.uppercased())
                                        .font(.system(size: 9, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                }
                                .padding(.horizontal, 7)
                                .padding(.vertical, 4)
                                .background(
                                    isSelected ? Color.orange.opacity(0.16) : Color.clear,
                                    in: RoundedRectangle(cornerRadius: 6)
                                )
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(maxHeight: 165)
            }
        }
        .padding(12)
        .frame(width: 310)
        .onAppear {
            loadLibraryLUTs()
        }
    }

    private func loadLibraryLUTs() {
        guard let lib = libHandle else { return }
        isLoadingLibraryLUTs = true
        Task.detached(priority: .userInitiated) {
            var seen = Set<String>()
            var out: [LibraryLUTEntry] = []
            func collect(_ qh: TroveQueryHandle?) {
                guard let qh else { return }
                let total = min(qh.total, 120)
                for pos in 0..<total {
                    guard let idx = qh.itemIdx(at: pos),
                          let path = lib.originalPath(itemIdx: idx),
                          !path.isEmpty,
                          !ICloudPlatformService.isDataless(path: path),
                          seen.insert(path).inserted
                    else { continue }
                    let brief = lib.itemBrief(itemIdx: idx)
                    let ext = (brief?.ext ?? URL(fileURLWithPath: path).pathExtension).lowercased()
                    guard ext == "cube" || ext == "3dl" || ext == "look" else { continue }
                    let name = (brief?.name.isEmpty == false)
                        ? brief!.name
                        : URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
                    out.append(LibraryLUTEntry(id: brief?.id ?? path, name: name, ext: ext, path: path))
                }
            }
            collect(lib.runQueryV2(q: "has:lut", sort: "name_asc"))
            if out.isEmpty {
                for ext in ["cube", "3dl", "look"] {
                    collect(lib.runQueryV2(ext: ext, sort: "name_asc"))
                }
            }
            out.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            await MainActor.run {
                self.libraryLUTs = out
                self.isLoadingLibraryLUTs = false
            }
        }
    }

    private func mountLibraryLUT(_ entry: LibraryLUTEntry) {
        let url = URL(fileURLWithPath: entry.path)
        Task.detached(priority: .userInitiated) {
            do {
                let parsedAsset = try LUT3DLoader.load(fromFileURL: url)
                let cube = CubeLUT3DData(from: parsedAsset)
                await MainActor.run {
                    self.mountedLUT = cube
                    self.lutEnabled = true
                    self.onToast(
                        TroveL10n.f("motion.lut.loaded", fallback: "已加载 3D LUT「%@」", cube.title),
                        .success
                    )
                }
            } catch {
                await MainActor.run {
                    self.onToast(error.localizedDescription, .warning)
                }
            }
        }
    }
}

// MARK: - 3. Collapsible Shot Markers / Notes Drawer

struct VideoMarkersDrawerView: View {
    let primaryURL: URL
    let assetTitle: String
    @ObservedObject var controller: LightboxVideoController
    var isWritable: Bool = true
    var readOnlyReason: String = ""
    let onToast: (String, ToastSeverity) -> Void
    let onClose: () -> Void

    @ViewState private var filterColor: VideoBookmarkColor? = nil
    @ViewState private var searchQuery: String = ""
    @ViewState private var editingBookmarkId: String? = nil
    @ViewState private var draftLabel: String = ""
    @ViewState private var draftNote: String = ""
    @ViewState private var draftColor: VideoBookmarkColor = .blue

    private var filteredBookmarks: [LightboxVideoBookmark] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return controller.bookmarks.filter { bm in
            if let fc = filterColor, bm.studioColor != fc { return false }
            if !q.isEmpty {
                return bm.label.lowercased().contains(q) || bm.note.lowercased().contains(q)
            }
            return true
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Drawer Header
            HStack(spacing: 6) {
                Image(systemName: "bookmark.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
                Text(TroveL10n.f("video.markers.drawer_title", fallback: "镜头标记 (%d)", controller.bookmarks.count))
                    .font(.callout.weight(.semibold))
                Spacer()

                Menu {
                    Button(TroveL10n.t("video.markers.export_fcpxml", fallback: "导出 FCPXML v1.10 (FCP / DaVinci)…")) {
                        exportMarkers(format: .fcpxml)
                    }
                    Button(TroveL10n.t("video.markers.export_edl", fallback: "导出 CMX 3600 EDL…")) {
                        exportMarkers(format: .edl)
                    }
                    Button(TroveL10n.t("video.markers.export_csv", fallback: "导出 CSV (Premiere / Frame.io)…")) {
                        exportMarkers(format: .csv)
                    }
                } label: {
                    Image(systemName: "square.and.arrow.up")
                        .font(.caption)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .disabled(controller.bookmarks.isEmpty)
                .accessibilityLabel(TroveL10n.t("video.markers.export_help", fallback: "导出标记至剪辑软件 (FCPXML / EDL / CSV)"))
                .help(TroveL10n.t("video.markers.export_help", fallback: "导出标记至剪辑软件 (FCPXML / EDL / CSV)"))

                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(TroveL10n.t("common.close", fallback: "关闭"))
                .help(TroveL10n.t("common.close", fallback: "关闭"))
            }

            // Add Point / Range Marker Buttons
            HStack(spacing: 6) {
                Button {
                    guard isWritable else {
                        if !readOnlyReason.isEmpty { onToast(readOnlyReason, .warning) }
                        return
                    }
                    let bm = controller.addBookmarkAtCurrentTime()
                    beginEdit(bm)
                } label: {
                    Label(TroveL10n.t("video.markers.add_point", fallback: "添加标记 (M)"), systemImage: "plus")
                        .font(.caption2.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 5)
                        .background(Color.accentColor.opacity(0.18), in: RoundedRectangle(cornerRadius: 7))
                }
                .buttonStyle(.plain)
                .disabled(!isWritable)
                .opacity(isWritable ? 1.0 : 0.45)
                .help(isWritable ? TroveL10n.t("video.markers.add_point", fallback: "添加标记 (M)") : readOnlyReason)

                Button {
                    guard isWritable else {
                        if !readOnlyReason.isEmpty { onToast(readOnlyReason, .warning) }
                        return
                    }
                    let bm = controller.addRangeBookmark()
                    beginEdit(bm)
                } label: {
                    Label(TroveL10n.t("video.markers.add_range", fallback: "区间标记 (⇧M)"), systemImage: "timeline.selection")
                        .font(.caption2.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 5)
                        .background(Color.orange.opacity(0.18), in: RoundedRectangle(cornerRadius: 7))
                }
                .buttonStyle(.plain)
                .disabled(!isWritable)
                .opacity(isWritable ? 1.0 : 0.45)
                .help(isWritable ? TroveL10n.t("video.markers.add_range", fallback: "区间标记 (⇧M)") : readOnlyReason)
            }

            // Color Category Filter Pills
            HStack(spacing: 5) {
                Button {
                    filterColor = nil
                } label: {
                    Text(TroveL10n.t("video.lens.ratio.all", fallback: "全部"))
                        .font(.caption2.weight(filterColor == nil ? .semibold : .regular))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2.5)
                        .background(filterColor == nil ? Color.accentColor.opacity(0.22) : Color.primary.opacity(0.07), in: Capsule())
                }
                .buttonStyle(.plain)

                ForEach(VideoBookmarkColor.allCases) { col in
                    let active = filterColor == col
                    Button {
                        filterColor = active ? nil : col
                    } label: {
                        Circle()
                            .fill(col.swiftUIColor)
                            .frame(width: 12, height: 12)
                            .overlay(Circle().strokeBorder(Color.white, lineWidth: active ? 2.0 : 0.0))
                            .scaleEffect(active ? 1.15 : 1.0)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(col.displayName)
                    .help(col.displayName)
                }
                Spacer()
            }

            if controller.bookmarks.count > 4 {
                TextField(TroveL10n.t("video.markers.search_placeholder", fallback: "搜索标记标题或备注…"), text: $searchQuery)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
            }

            // Marker List
            if filteredBookmarks.isEmpty {
                VStack(spacing: 6) {
                    Spacer()
                    Image(systemName: "bookmark")
                        .font(.title3)
                        .foregroundStyle(.tertiary)
                    Text(TroveL10n.t("video.markers.empty", fallback: "按 M 添加镜头标记，按 ⇧M 添加区间标记"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(filteredBookmarks) { bm in
                            markerRow(bm)
                        }
                    }
                }
            }
        }
        .padding(12)
        .frame(width: 280)
        .background(TroveGlassTokens.darkStageSurfaceFill, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(TroveGlassTokens.darkStageBorder, lineWidth: 0.75)
        )
    }

    @ViewBuilder
    private func markerRow(_ bm: LightboxVideoBookmark) -> some View {
        let isEditing = (editingBookmarkId == bm.id)
        let fps = Double(controller.nominalFrameRate)
        let startTC = VideoOutboundExporter.formatSMPTE(seconds: bm.timestampSeconds, fps: fps)

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Circle()
                    .fill(bm.studioColor.swiftUIColor)
                    .frame(width: 8, height: 8)

                Button {
                    if let end = bm.endTimestampSeconds, end > bm.timestampSeconds {
                        if !controller.selectClip(bm.timestampSeconds...end) {
                            onToast(ClipText.t("invalid"), .warning)
                        }
                    } else {
                        controller.clearABLoop()
                        controller.seek(toSeconds: bm.timestampSeconds)
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(startTC)
                            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(Color.accentColor)
                        if let end = bm.endTimestampSeconds {
                            Text("→ \(VideoOutboundExporter.formatSMPTE(seconds: end, fps: fps))")
                                .font(.system(size: 9.5, design: .monospaced))
                                .foregroundStyle(.orange)
                        }
                    }
                }
                .buttonStyle(.plain)

                Spacer()

                Button {
                    guard isWritable else {
                        if !readOnlyReason.isEmpty { onToast(readOnlyReason, .warning) }
                        return
                    }
                    if isEditing { commitEdit(original: bm) } else { beginEdit(bm) }
                } label: {
                    Image(systemName: isEditing ? "checkmark" : "pencil")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(isEditing ? Color.green : Color.secondary)
                        .frame(minWidth: 24, minHeight: 24).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(isWritable ? (isEditing ? TroveL10n.t("common.save", fallback: "保存") : TroveL10n.t("common.edit", fallback: "编辑")) : readOnlyReason)
                .accessibilityLabel(isEditing ? TroveL10n.t("common.save", fallback: "保存") : TroveL10n.t("common.edit", fallback: "编辑"))
                .disabled(!isWritable)
                .opacity(isWritable ? 1.0 : 0.45)

                Button {
                    guard isWritable else {
                        if !readOnlyReason.isEmpty { onToast(readOnlyReason, .warning) }
                        return
                    }
                    if editingBookmarkId == bm.id { editingBookmarkId = nil }
                    controller.removeBookmark(id: bm.id)
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 24, minHeight: 24).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(isWritable ? TroveL10n.t("common.delete", fallback: "删除") : readOnlyReason)
                .accessibilityLabel(TroveL10n.t("common.delete", fallback: "删除"))
                .disabled(!isWritable)
                .opacity(isWritable ? 1.0 : 0.45)
            }

            if isEditing {
                VStack(alignment: .leading, spacing: 5) {
                    TextField(TroveL10n.t("video.markers.title_placeholder", fallback: "标记标题"), text: $draftLabel)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)
                        .onSubmit { commitEdit(original: bm) }

                    TextField(TroveL10n.t("video.markers.note_placeholder", fallback: "镜头备注（构图/运镜/修改意见…）"), text: $draftNote, axis: .vertical)
                        .lineLimit(2...4)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)

                    HStack(spacing: 6) {
                        ForEach(VideoBookmarkColor.allCases) { col in
                            Button {
                                draftColor = col
                            } label: {
                                Circle()
                                    .fill(col.swiftUIColor)
                                    .frame(width: 14, height: 14)
                                    .overlay(Circle().strokeBorder(Color.white, lineWidth: draftColor == col ? 2 : 0))
                            }
                            .buttonStyle(.plain)
                        }
                        Spacer()
                        Button(TroveL10n.t("stage.action.save", fallback: "保存")) {
                            commitEdit(original: bm)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.mini)
                    }
                }
            } else {
                Button {
                    if let end = bm.endTimestampSeconds, end > bm.timestampSeconds {
                        if !controller.selectClip(bm.timestampSeconds...end) {
                            onToast(ClipText.t("invalid"), .warning)
                        }
                    } else {
                        controller.clearABLoop()
                        controller.seek(toSeconds: bm.timestampSeconds)
                    }
                } label: {
                    Text(bm.label.isEmpty ? TroveL10n.t("video.markers.untitled", fallback: "未命名标记") : bm.label)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if !bm.note.isEmpty {
                    Text(bm.note)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                }
            }
        }
        .padding(8)
        .background(Color.primary.opacity(isEditing ? 0.10 : 0.05), in: RoundedRectangle(cornerRadius: 8))
    }

    private func beginEdit(_ bm: LightboxVideoBookmark) {
        editingBookmarkId = bm.id
        draftLabel = bm.label
        draftNote = bm.note
        draftColor = bm.studioColor
    }

    private func commitEdit(original: LightboxVideoBookmark) {
        guard isWritable else {
            if !readOnlyReason.isEmpty { onToast(readOnlyReason, .warning) }
            editingBookmarkId = nil
            return
        }
        var updated = original
        updated.label = draftLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.note = draftNote.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.color = draftColor.rawValue
        controller.updateBookmark(updated)
        editingBookmarkId = nil
    }

    private enum MarkerExportFormat {
        case fcpxml, edl, csv
    }

    private func exportMarkers(format: MarkerExportFormat) {
        let items = controller.bookmarks.map(\.asExportItem)
        guard !items.isEmpty else { return }
        let stem = assetTitle.isEmpty ? primaryURL.deletingPathExtension().lastPathComponent : assetTitle

        let panel = NSSavePanel()
        switch format {
        case .fcpxml:
            panel.nameFieldStringValue = "\(stem)_markers.fcpxml"
            panel.allowedContentTypes = [UTType(filenameExtension: "fcpxml") ?? .xml]
        case .edl:
            panel.nameFieldStringValue = "\(stem)_markers.edl"
            panel.allowedContentTypes = [UTType(filenameExtension: "edl") ?? .plainText]
        case .csv:
            panel.nameFieldStringValue = "\(stem)_markers.csv"
            panel.allowedContentTypes = [.commaSeparatedText]
        }
        guard panel.runModal() == .OK, let dst = panel.url else { return }

        do {
            let fps = Double(controller.nominalFrameRate)
            switch format {
            case .fcpxml:
                try VideoOutboundExporter.exportFCPXML(
                    markers: items,
                    assetURL: primaryURL,
                    assetTitle: stem,
                    durationSeconds: controller.durationSeconds,
                    fps: fps,
                    to: dst
                )
            case .edl:
                try VideoOutboundExporter.exportEDL(
                    markers: items,
                    assetTitle: stem,
                    fps: fps,
                    to: dst
                )
            case .csv:
                try VideoOutboundExporter.exportCSV(
                    markers: items,
                    assetTitle: stem,
                    fps: fps,
                    to: dst
                )
            }
            onToast(
                TroveL10n.f("video.markers.exported", fallback: "已导出 %d 条标记至 %@", items.count, dst.lastPathComponent),
                .success
            )
        } catch {
            onToast(error.localizedDescription, .warning)
        }
    }
}

// MARK: - 4. Collapsible Transcript & Subtitles Drawer (Read-Only Sibling .srt/.vtt + Embedded Legible + On-Device Speech)

enum SubtitleFileParser {
    /// Read-only discovery of sibling `.srt` / `.vtt` subtitle files matching the video stem in the same folder.
    nonisolated static func discoverSiblingSubtitleURL(for videoURL: URL) -> URL? {
        let dir = videoURL.deletingLastPathComponent()
        let stem = videoURL.deletingPathExtension().lastPathComponent
        let fm = FileManager.default
        for ext in ["srt", "vtt", "SRT", "VTT"] {
            let candidate = dir.appendingPathComponent("\(stem).\(ext)")
            if fm.fileExists(atPath: candidate.path), !ICloudPlatformService.isDataless(path: candidate.path) {
                return candidate
            }
        }
        // Check language-suffixed siblings like `clip.zh.srt` / `clip.en.vtt`
        if let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
            let prefix = stem.lowercased() + "."
            for u in items {
                let lowExt = u.pathExtension.lowercased()
                guard lowExt == "srt" || lowExt == "vtt" else { continue }
                let lowName = u.deletingPathExtension().lastPathComponent.lowercased()
                if (lowName == stem.lowercased() || lowName.hasPrefix(prefix)),
                   !ICloudPlatformService.isDataless(path: u.path)
                {
                    return u
                }
            }
        }
        return nil
    }

    nonisolated static func parse(url: URL) -> [TranscriptSegment] {
        guard !ICloudPlatformService.isDataless(path: url.path),
              let data = try? Data(contentsOf: url, options: .mappedIfSafe),
              data.count <= 8 * 1024 * 1024,
              let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1)
        else { return [] }
        return parseText(text)
    }

    nonisolated static func parseText(_ raw: String) -> [TranscriptSegment] {
        let normalized = raw.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let blocks = normalized.components(separatedBy: "\n\n")
        var out: [TranscriptSegment] = []
        out.reserveCapacity(blocks.count)

        for block in blocks {
            let lines = block
                .split(separator: "\n", omittingEmptySubsequences: true)
                .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            guard let arrowIdx = lines.firstIndex(where: { $0.contains("-->") }) else { continue }
            let timeLine = lines[arrowIdx]
            let parts = timeLine.components(separatedBy: "-->")
            guard parts.count >= 2,
                  let start = parseTimestamp(parts[0]),
                  let end = parseTimestamp(parts[1])
            else { continue }
            let cueLines = lines.dropFirst(arrowIdx + 1)
                .map { stripHTMLTags($0) }
                .filter { !$0.isEmpty }
            guard !cueLines.isEmpty else { continue }
            out.append(TranscriptSegment(startSec: start, endSec: max(start, end), text: cueLines.joined(separator: " ")))
        }
        return out
    }

    private nonisolated static func parseTimestamp(_ raw: String) -> Double? {
        let token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: \.isWhitespace).first.map(String.init) ?? ""
        let clean = token.replacingOccurrences(of: ",", with: ".")
        let parts = clean.split(separator: ":").map(String.init)
        if parts.count == 3, let h = Double(parts[0]), let m = Double(parts[1]), let s = Double(parts[2]) {
            return max(0, h * 3600 + m * 60 + s)
        }
        if parts.count == 2, let m = Double(parts[0]), let s = Double(parts[1]) {
            return max(0, m * 60 + s)
        }
        return nil
    }

    private nonisolated static func stripHTMLTags(_ s: String) -> String {
        var result = ""
        result.reserveCapacity(s.count)
        var inside = false
        for ch in s {
            if ch == "<" { inside = true; continue }
            if ch == ">" { inside = false; continue }
            if !inside { result.append(ch) }
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

struct VideoTranscriptDrawerView: View {
    let itemId: String
    let canMark: Bool
    let readOnlyReason: String
    let primaryURL: URL
    let aiPrivacy: Int
    let folderAllowed: Bool
    @ObservedObject var controller: LightboxVideoController
    @ObservedObject private var transcriptionManager = MediaTranscriptionManager.shared
    let onToast: (String, ToastSeverity) -> Void
    let onClose: () -> Void

    @ViewState private var segments: [TranscriptSegment] = []
    @ViewState private var sourceLabel: String = ""
    @ViewState private var embeddedLegibleTracksCount: Int = 0
    @ViewState private var selectedLocaleId: String = ""
    @ViewState private var searchQuery: String = ""
    @ViewState private var statusMessage: String? = nil
    @ViewState private var loadTask: Task<Void, Never>? = nil

    private var transcriptionKey: String {
        itemId.isEmpty ? primaryURL.path : itemId
    }

    private var isTranscribing: Bool {
        transcriptionManager.isTranscribing(assetKey: transcriptionKey)
    }

    private var filteredSegments: [TranscriptSegment] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return segments }
        return segments.filter { $0.text.lowercased().contains(q) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "captions.bubble.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
                Text(TroveL10n.t("video.transcript.drawer_title", fallback: "字幕与语音转写"))
                    .font(.callout.weight(.semibold))
                Spacer()
                if !segments.isEmpty {
                    Button {
                        let full = segments.map { "[\(TroveFormat.duration($0.startSec))] \($0.text)" }.joined(separator: "\n")
                        TrovePasteboard.copy(full)
                        onToast(TroveL10n.t("video.transcript.copied", fallback: "已复制全部字幕文本"), .success)
                    } label: {
                        Image(systemName: "doc.on.doc")
                            .font(.caption)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(TroveL10n.t("video.transcript.copy_all", fallback: "复制全部字幕"))
                    .help(TroveL10n.t("video.transcript.copy_all", fallback: "复制全部字幕"))
                }
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(TroveL10n.t("common.close", fallback: "关闭"))
                .help(TroveL10n.t("common.close", fallback: "关闭"))
            }

            // Source & Embedded Subtitle Track Info
            HStack(spacing: 6) {
                if !sourceLabel.isEmpty {
                    Text(sourceLabel)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if embeddedLegibleTracksCount > 0 {
                    Text(TroveL10n.f("video.transcript.embedded_tracks", fallback: "内嵌字幕轨 %d", embeddedLegibleTracksCount))
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.cyan)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.cyan.opacity(0.16), in: Capsule())
                }
                Spacer()
            }

            // On-Device Transcription Controls (Locale + 1-Click Run)
            HStack(spacing: 6) {
                Picker("", selection: $selectedLocaleId) {
                    ForEach(AudioIntelligence.localeOptions) { opt in
                        Text(opt.displayLabel).tag(opt.id)
                    }
                }
                .labelsHidden()
                .controlSize(.small)
                .frame(maxWidth: 96)

                Button {
                    runOnDeviceTranscription()
                } label: {
                    HStack(spacing: 4) {
                        if isTranscribing {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: "waveform.badge.magnifyingglass")
                                .font(.caption2)
                        }
                        Text(
                            isTranscribing
                                ? TroveL10n.t("video.transcript.running", fallback: "端侧转写中…")
                                : TroveL10n.t("video.transcript.run_btn", fallback: "端侧语音转写")
                        )
                        .font(.caption2.weight(.semibold))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 5)
                    .background(Color.accentColor.opacity(0.20), in: RoundedRectangle(cornerRadius: 7))
                }
                .buttonStyle(.plain)
                .disabled(isTranscribing || !AudioIntelligence.isIndexingPermitted(aiPrivacy: aiPrivacy, folderAllowed: folderAllowed))

                if isTranscribing {
                    Button {
                        transcriptionManager.cancelTranscription(assetKey: transcriptionKey)
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help(TroveL10n.t("video.transcript.cancel", fallback: "取消语音转写"))
                    .accessibilityLabel(TroveL10n.t("video.transcript.cancel", fallback: "取消语音转写"))
                }
            }

            if let msg = statusMessage, !msg.isEmpty {
                Text(msg)
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .lineLimit(3)
            }

            if !segments.isEmpty {
                TextField(TroveL10n.t("video.transcript.search_placeholder", fallback: "搜索字幕关键词…"), text: $searchQuery)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 5) {
                        ForEach(filteredSegments) { seg in
                            let isCurrent = controller.currentTimeSeconds >= seg.startSec
                                && controller.currentTimeSeconds <= max(seg.endSec, seg.startSec + 1.5)
                            Button {
                                selectSegment(seg, save: false)
                            } label: {
                                HStack(alignment: .top, spacing: 7) {
                                    Text(TroveFormat.duration(seg.startSec))
                                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(isCurrent ? Color.accentColor : Color.secondary)
                                        .frame(width: 40, alignment: .leading)
                                    Text(seg.text)
                                        .font(.caption)
                                        .foregroundStyle(isCurrent ? Color.primary : Color.primary.opacity(0.84))
                                        .multilineTextAlignment(.leading)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .padding(.horizontal, 7)
                                .padding(.vertical, 5)
                                .background(
                                    isCurrent ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.04),
                                    in: RoundedRectangle(cornerRadius: 7)
                                )
                            }
                            .buttonStyle(.plain)
                            .help(ClipText.t("selectTranscript"))
                            .contextMenu {
                                Button(ClipText.t("selectTranscript")) { selectSegment(seg, save: false) }
                                Button(ClipText.t("markTranscript")) { selectSegment(seg, save: true) }
                                    .disabled(!canMark)
                                    .help(canMark ? ClipText.t("markTranscript") : readOnlyReason)
                            }
                        }
                    }
                }
            } else if !isTranscribing {
                VStack(spacing: 6) {
                    Spacer()
                    Image(systemName: "captions.bubble")
                        .font(.title3)
                        .foregroundStyle(.tertiary)
                    Text(
                        TroveL10n.t(
                            "video.transcript.empty",
                            fallback: "未发现同行 .srt / .vtt 字幕文件，可点按上方按钮进行端侧离线语音转写"
                        )
                    )
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(12)
        .frame(width: 280)
        .background(TroveGlassTokens.darkStageSurfaceFill, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(TroveGlassTokens.darkStageBorder, lineWidth: 0.75)
        )
        .onAppear { loadInitialSubtitles() }
        .troveOnChange(of: primaryURL) { _, _ in loadInitialSubtitles() }
        .troveOnChange(of: transcriptionManager.lastOutcomesByKey[transcriptionKey]) { _, outcome in
            guard let outcome else { return }
            applyTranscriptionOutcome(outcome)
        }
        .onDisappear {
            // Only cancel lightweight subtitle file discovery; on-device transcription runs detached
            // in `MediaTranscriptionManager.shared` and continues cleanly out of sight.
            loadTask?.cancel()
            loadTask = nil
        }
    }

    private func selectSegment(_ segment: TranscriptSegment, save: Bool) {
        let timeline = ClipTimeline(duration: controller.durationSeconds)
        guard let range = timeline.transcriptRange(segment), controller.selectClip(range) else {
            onToast(ClipText.t("invalid"), .warning)
            return
        }
        if save && canMark { controller.addRangeBookmark(label: segment.text) }
    }

    private func applyTranscriptionOutcome(_ outcome: MediaTranscriptionManager.CompletedOutcome) {
        switch outcome.status {
        case .success(let segs):
            self.segments = segs
            self.sourceLabel = TroveL10n.t("video.transcript.source_ondevice", fallback: "Apple 端侧语音转写")
            self.statusMessage = nil
        default:
            self.statusMessage = outcome.status.userMessage
        }
    }

    private func loadInitialSubtitles() {
        loadTask?.cancel()
        segments = []
        sourceLabel = ""
        statusMessage = nil
        let url = primaryURL
        let aid = transcriptionKey
        if let recent = transcriptionManager.latestOutcome(for: aid), !recent.segments.isEmpty {
            applyTranscriptionOutcome(recent)
        }
        loadTask = Task {
            let siblingURL = await Task.detached(priority: .utility) {
                SubtitleFileParser.discoverSiblingSubtitleURL(for: url)
            }.value
            let legibleCount: Int = await Task.detached(priority: .utility) {
                guard !ICloudPlatformService.isDataless(path: url.path) else { return 0 }
                let asset = AVURLAsset(url: url)
                let tracks = (try? await asset.loadTracks(withMediaCharacteristic: .legible)) ?? []
                return tracks.count
            }.value

            var parsed: [TranscriptSegment] = []
            var label = ""
            if let subURL = siblingURL {
                parsed = await Task.detached(priority: .utility) {
                    SubtitleFileParser.parse(url: subURL)
                }.value
                if !parsed.isEmpty {
                    label = TroveL10n.f("video.transcript.source_file", fallback: "外部字幕：%@", subURL.lastPathComponent)
                }
            }
            if parsed.isEmpty,
               let cached = AudioIntelligence.loadCachedAnalysis(assetId: aid, filePath: url.path),
               !cached.segments.isEmpty
            {
                parsed = cached.segments
                label = TroveL10n.t("video.transcript.source_cached", fallback: "端侧缓存转写")
            }

            guard !Task.isCancelled else { return }
            await MainActor.run {
                self.embeddedLegibleTracksCount = legibleCount
                if !parsed.isEmpty || self.segments.isEmpty {
                    self.segments = parsed
                    self.sourceLabel = label
                }
            }
        }
    }

    private func runOnDeviceTranscription() {
        statusMessage = nil
        let locOption = AudioIntelligence.localeOptions.first(where: { $0.id == selectedLocaleId })
            ?? AudioIntelligence.localeOptions[0]
        transcriptionManager.startTranscription(
            assetKey: transcriptionKey,
            audioPath: primaryURL.path,
            displayTitle: primaryURL.deletingPathExtension().lastPathComponent,
            aiPrivacy: aiPrivacy,
            folderAllowed: folderAllowed,
            locale: locOption.resolvedLocale,
            includeSoundTags: false
        )
    }
}

// MARK: - 5. 100% Native Outbound Actions Menu (Copy/Export/Import Frame, Trim Subclip, GIF, Contact Sheet, Markers)

struct VideoOutboundActionsMenu: View {
    let owner: AppState?
    let itemID: String
    let primaryURL: URL
    let assetTitle: String
    @ObservedObject var controller: LightboxVideoController
    let activeLUT: CubeLUT3DData?
    let lutEnabled: Bool
    let lutIntensity: Float
    let mirrorHorizontal: Bool
    let userRotationDeg: Int
    let canImportFrame: Bool
    let readOnlyReason: String
    let onSaveFrameToLibrary: (CGImage, Double) -> Void
    let onOpenQuickLook: () -> Void
    let onOpenDefaultApp: () -> Void
    let onToast: (String, ToastSeverity) -> Void
    var onDistillHighlight: ((URL, Bool) async -> Bool)? = nil

    @ViewState private var isExporting: Bool = false

    private var markedRanges: [ClosedRange<Double>] {
        controller.bookmarks.compactMap { mark in
            guard let end = mark.endTimestampSeconds, end > mark.timestampSeconds + 0.05 else { return nil }
            return mark.timestampSeconds...end
        }
    }

    private var hasValidRange: Bool {
        if let a = controller.loopInSeconds, let b = controller.loopOutSeconds, b > a + 0.05 {
            return true
        }
        return false
    }

    private var activeLUTAsset: LUT3DAsset? {
        guard lutEnabled, let lut = activeLUT else { return nil }
        return lut.toLUT3DAsset()
    }

    var body: some View {
        Menu {
            Section(TroveL10n.t("video.outbound.section.frame", fallback: "当前帧")) {
                Button {
                    copyCurrentFrame()
                } label: {
                    Label(TroveL10n.t("video.outbound.copy_frame", fallback: "复制当前帧 (⌘⇧C)"), systemImage: "doc.on.doc")
                }

                Menu(TroveL10n.t("video.outbound.export_frame", fallback: "导出当前帧…")) {
                    Button("PNG (Display P3)") { exportCurrentFrame(format: .png) }
                    Button("JPEG (92%)") { exportCurrentFrame(format: .jpeg) }
                    Button("HEIC (Display P3)") { exportCurrentFrame(format: .heic) }
                }

                Button {
                    saveFrameToLibrary()
                } label: {
                    Label(TroveL10n.t("video.outbound.save_frame_lib", fallback: "保存当前帧入库（关联原视频）"), systemImage: "camera.aperture")
                }
                .disabled(!canImportFrame)
            }

            Section(TroveL10n.t("video.outbound.section.clip", fallback: "剪辑与接触表")) {
                Menu(
                    hasValidRange
                        ? TroveL10n.t("video.outbound.trim_subclip", fallback: "裁剪并导出 I..O 片段")
                        : TroveL10n.t("video.outbound.trim_subclip_need_io", fallback: "裁剪片段（请先按 I / O 设区间）")
                ) {
                    ForEach(VideoSubclipPreset.allCases) { preset in
                        Button(preset.displayLabel) {
                            exportSubclip(preset: preset)
                        }
                    }
                }
                .disabled(!hasValidRange)

                Menu(TroveL10n.f("clip.markedRanges", fallback: "分别导出 %lld 个区间标记…", markedRanges.count)) {
                    ForEach(VideoSubclipPreset.allCases) { preset in
                        Button(preset.displayLabel) { exportMarkedRanges(preset: preset) }
                    }
                }
                .disabled(markedRanges.isEmpty)

                Menu {
                    Button {
                        distillHighlight(markOriginalReject: false)
                    } label: {
                        Label(
                            TroveL10n.t("video.outbound.distill_keep_orig", fallback: "仅留高光入库（保留原片）"),
                            systemImage: "sparkles.rectangle.stack"
                        )
                    }

                    Button {
                        distillHighlight(markOriginalReject: true)
                    } label: {
                        Label(
                            TroveL10n.t("video.outbound.distill_reject_orig", fallback: "仅留高光入库并标原片淘汰"),
                            systemImage: "scissors"
                        )
                    }
                } label: {
                    Label(
                        hasValidRange
                            ? TroveL10n.t("video.outbound.distill_highlight", fallback: "仅留高光提纯入库 (I..O)")
                            : TroveL10n.t("video.outbound.distill_highlight_need_io", fallback: "仅留高光提纯（请先按 I / O 设区间）"),
                        systemImage: "scissors"
                    )
                }
                .disabled(!hasValidRange || !canImportFrame || onDistillHighlight == nil || isExporting)

                Button {
                    exportAnimatedGIF()
                } label: {
                    Label(TroveL10n.t("video.outbound.export_gif", fallback: "导出 I..O 动图 GIF…"), systemImage: "photo.on.rectangle.angled")
                }
                .disabled(!hasValidRange)

                Button {
                    exportContactSheet()
                } label: {
                    Label(TroveL10n.t("video.outbound.export_contact_sheet", fallback: "导出 4×4 故事板接触表 PNG…"), systemImage: "rectangle.grid.3x2")
                }
            }

            Section(TroveL10n.t("video.outbound.section.markers", fallback: "NLE 镜头标记")) {
                Button(TroveL10n.t("video.markers.export_fcpxml", fallback: "导出 FCPXML v1.10 (FCP / DaVinci)…")) {
                    exportMarkersFile(ext: "fcpxml")
                }
                .disabled(controller.bookmarks.isEmpty)

                Button(TroveL10n.t("video.markers.export_edl", fallback: "导出 CMX 3600 EDL…")) {
                    exportMarkersFile(ext: "edl")
                }
                .disabled(controller.bookmarks.isEmpty)

                Button(TroveL10n.t("video.markers.export_csv", fallback: "导出 CSV (Premiere / Frame.io)…")) {
                    exportMarkersFile(ext: "csv")
                }
                .disabled(controller.bookmarks.isEmpty)
            }

            Section {
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([primaryURL])
                } label: {
                    Label(TroveL10n.t("video.outbound.reveal_finder", fallback: "在 Finder 中显示"), systemImage: "folder")
                }

                Button(action: onOpenQuickLook) {
                    Label(TroveL10n.t("video.outbound.quicklook", fallback: "系统 QuickLook 预览"), systemImage: "eye")
                }

                Button(action: onOpenDefaultApp) {
                    Label(TroveL10n.t("video.outbound.open_default", fallback: "使用默认应用打开"), systemImage: "arrow.up.forward.app")
                }
            }
        } label: {
            HStack(spacing: 4) {
                if isExporting {
                    ProgressView().controlSize(.mini)
                } else {
                    Image(systemName: "square.and.arrow.up")
                        .font(.system(size: 11, weight: .semibold))
                }
                Text(TroveL10n.t("video.outbound.menu_label", fallback: "导出"))
                    .font(.caption.weight(.medium))
            }
            .foregroundStyle(.primary)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(TroveGlassTokens.darkStageSurfaceFill, in: Capsule())
            .overlay(Capsule().strokeBorder(TroveGlassTokens.darkStageBorder, lineWidth: 0.5))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }

    func copyCurrentFrame() {
        let url = primaryURL
        let sec = controller.currentTimeSeconds
        let lut = activeLUTAsset
        let intensity = lutIntensity
        let mirror = mirrorHorizontal
        let rot = userRotationDeg
        isExporting = true
        Task {
            do {
                try await VideoOutboundExporter.copyFrameToPasteboard(
                    url: url,
                    at: sec,
                    lut: lut,
                    lutIntensity: intensity,
                    mirror: mirror,
                    userRotationDeg: rot
                )
                await MainActor.run {
                    self.isExporting = false
                    self.onToast(TroveL10n.t("video.outbound.frame_copied", fallback: "已复制当前视频帧到剪贴板"), .success)
                }
            } catch {
                await MainActor.run {
                    self.isExporting = false
                    self.onToast(error.localizedDescription, .warning)
                }
            }
        }
    }

    private func exportCurrentFrame(format: VideoFrameFormat) {
        let stem = assetTitle.isEmpty ? primaryURL.deletingPathExtension().lastPathComponent : assetTitle
        let secInt = Int(max(0, controller.currentTimeSeconds).rounded(.down))
        guard let dst = TroveFilePanel.saveFile(
            defaultName: "\(stem)_\(String(format: "%02d%02d", secInt / 60, secInt % 60)).\(format.fileExtension)",
            allowedContentTypes: [UTType(format.utTypeIdentifier as String) ?? .png]
        ) else { return }

        let url = primaryURL
        let sec = controller.currentTimeSeconds
        let lut = activeLUTAsset
        let intensity = lutIntensity
        let mirror = mirrorHorizontal
        let rot = userRotationDeg
        isExporting = true
        Task {
            do {
                try await VideoOutboundExporter.exportFrame(
                    url: url,
                    at: sec,
                    to: dst,
                    format: format,
                    lut: lut,
                    lutIntensity: intensity,
                    mirror: mirror,
                    userRotationDeg: rot
                )
                await MainActor.run {
                    self.isExporting = false
                    self.onToast(
                        TroveL10n.f("video.outbound.frame_exported", fallback: "已导出当前帧：%@", dst.lastPathComponent),
                        .success
                    )
                }
            } catch {
                await MainActor.run {
                    self.isExporting = false
                    self.onToast(error.localizedDescription, .warning)
                }
            }
        }
    }

    private func saveFrameToLibrary() {
        guard canImportFrame else {
            onToast(readOnlyReason, .warning)
            return
        }
        let url = primaryURL
        let sec = controller.currentTimeSeconds
        let lut = activeLUTAsset
        let intensity = lutIntensity
        let mirror = mirrorHorizontal
        let rot = userRotationDeg
        isExporting = true
        Task {
            do {
                let cg = try await VideoOutboundExporter.extractFrame(
                    url: url,
                    at: sec,
                    lut: lut,
                    lutIntensity: intensity,
                    mirrorHorizontal: mirror,
                    userRotationDeg: rot
                )
                await MainActor.run {
                    self.isExporting = false
                    self.onSaveFrameToLibrary(cg, sec)
                }
            } catch {
                await MainActor.run {
                    self.isExporting = false
                    self.onToast(error.localizedDescription, .warning)
                }
            }
        }
    }

    private func exportMarkedRanges(preset: VideoSubclipPreset) {
        let ranges = markedRanges
        guard !ranges.isEmpty,
              let folder = TroveFilePanel.chooseDirectory(title: ClipText.t("chooseFolder")) else { return }
        let state = owner ?? WorkspaceWindowManager.shared.activeAppState
        state.exportMarkedClips(itemID: itemID, source: primaryURL, ranges: ranges, preset: preset, folder: folder)
    }

    private func exportSubclip(preset: VideoSubclipPreset) {
        guard let a = controller.loopInSeconds, let b = controller.loopOutSeconds, b > a + 0.05 else { return }
        let stem = assetTitle.isEmpty ? primaryURL.deletingPathExtension().lastPathComponent : assetTitle
        let ext = preset == .passthrough ? primaryURL.pathExtension.lowercased() : preset.preferredExtension
        let safeExt = ext.isEmpty ? "mp4" : ext
        guard let dst = TroveFilePanel.saveFile(
            defaultName: "\(stem)_clip_\(Int(a))s-\(Int(b))s.\(safeExt)",
            allowedContentTypes: [UTType(filenameExtension: safeExt) ?? .mpeg4Movie]
        ) else { return }

        let url = primaryURL
        let exportCtl = WorkspaceWindowManager.shared.activeAppState.exportController
        exportCtl.runDetachedVideoOutboundTask(
            title: TroveL10n.t("task.video_subclip", fallback: "导出视频片段"),
            detail: dst.lastPathComponent,
            revealURLOnSuccess: dst
        ) {
            try await VideoOutboundExporter.exportSubclip(
                url: url,
                inTime: a,
                outTime: b,
                to: dst,
                preset: preset
            )
            return TroveL10n.f("video.outbound.subclip_exported", fallback: "已导出片段：%@", dst.lastPathComponent)
        }
    }

    private func distillHighlight(markOriginalReject: Bool) {
        guard canImportFrame else {
            onToast(readOnlyReason, .warning)
            return
        }
        guard let onDistillHighlight else { return }
        guard let a = controller.loopInSeconds, let b = controller.loopOutSeconds, b > a + 0.05 else {
            onToast(
                TroveL10n.t("video.outbound.distill_need_io_toast", fallback: "请先按 I 和 O 设置高光入/出点区间"),
                .warning
            )
            return
        }
        let rawStem = assetTitle.isEmpty ? primaryURL.deletingPathExtension().lastPathComponent : assetTitle
        let badChars = CharacterSet(charactersIn: "/\\:*?\"<>|\0")
        let cleanedStem = rawStem
            .components(separatedBy: badChars)
            .joined(separator: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let stem = cleanedStem.isEmpty ? "clip" : cleanedStem
        let origExt = primaryURL.pathExtension.lowercased()
        let outExt = ["mov", "mp4", "m4v"].contains(origExt) ? origExt : "mp4"
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("trove-distill-\(UUID().uuidString)", isDirectory: true)
        let tempFileURL = tempDir.appendingPathComponent("\(stem)_highlight_\(Int(a))s-\(Int(b))s.\(outExt)")
        let sourceURL = primaryURL

        let exportCtl = WorkspaceWindowManager.shared.activeAppState.exportController
        exportCtl.runDetachedVideoOutboundTask(
            title: TroveL10n.t("task.video_distill", fallback: "提纯高光片段入库"),
            detail: stem
        ) {
            defer {
                try? FileManager.default.removeItem(at: tempDir)
            }
            try await VideoOutboundExporter.exportSubclip(
                url: sourceURL,
                inTime: a,
                outTime: b,
                to: tempFileURL,
                preset: .passthrough
            )
            _ = await onDistillHighlight(tempFileURL, markOriginalReject)
            return nil
        }
    }

    private func exportAnimatedGIF() {
        guard let a = controller.loopInSeconds, let b = controller.loopOutSeconds, b > a + 0.05 else { return }
        let stem = assetTitle.isEmpty ? primaryURL.deletingPathExtension().lastPathComponent : assetTitle
        guard let dst = TroveFilePanel.saveFile(
            defaultName: "\(stem)_\(Int(a))s-\(Int(b))s.gif",
            allowedContentTypes: [.gif]
        ) else { return }

        let url = primaryURL
        let exportCtl = WorkspaceWindowManager.shared.activeAppState.exportController
        exportCtl.runDetachedVideoOutboundTask(
            title: TroveL10n.t("task.video_gif", fallback: "导出动态 GIF"),
            detail: dst.lastPathComponent,
            revealURLOnSuccess: dst
        ) {
            try await VideoOutboundExporter.exportAnimatedGIF(
                url: url,
                inTime: a,
                outTime: b,
                to: dst
            )
            return TroveL10n.f("video.outbound.gif_exported", fallback: "已导出 GIF：%@", dst.lastPathComponent)
        }
    }

    private func exportContactSheet() {
        let stem = assetTitle.isEmpty ? primaryURL.deletingPathExtension().lastPathComponent : assetTitle
        guard let dst = TroveFilePanel.saveFile(
            defaultName: "\(stem)_contact_sheet.png",
            allowedContentTypes: [.png]
        ) else { return }

        let url = primaryURL
        let exportCtl = WorkspaceWindowManager.shared.activeAppState.exportController
        exportCtl.runDetachedVideoOutboundTask(
            title: TroveL10n.t("task.video_contact_sheet", fallback: "导出视频接触表"),
            detail: dst.lastPathComponent,
            revealURLOnSuccess: dst
        ) {
            try await VideoOutboundExporter.exportContactSheetPNG(
                url: url,
                to: dst,
                columns: 4,
                rows: 4,
                title: stem
            )
            return TroveL10n.f("video.outbound.contact_sheet_exported", fallback: "已导出接触表：%@", dst.lastPathComponent)
        }
    }

    private func exportMarkersFile(ext: String) {
        let items = controller.bookmarks.map(\.asExportItem)
        guard !items.isEmpty else { return }
        let stem = assetTitle.isEmpty ? primaryURL.deletingPathExtension().lastPathComponent : assetTitle
        guard let dst = TroveFilePanel.saveFile(
            defaultName: "\(stem)_markers.\(ext)",
            allowedContentTypes: [UTType(filenameExtension: ext) ?? .plainText]
        ) else { return }
        do {
            let fps = Double(controller.nominalFrameRate)
            if ext == "fcpxml" {
                try VideoOutboundExporter.exportFCPXML(markers: items, assetURL: primaryURL, assetTitle: stem, durationSeconds: controller.durationSeconds, fps: fps, to: dst)
            } else if ext == "edl" {
                try VideoOutboundExporter.exportEDL(markers: items, assetTitle: stem, fps: fps, to: dst)
            } else {
                try VideoOutboundExporter.exportCSV(markers: items, assetTitle: stem, fps: fps, to: dst)
            }
            onToast(
                TroveL10n.f("video.markers.exported", fallback: "已导出 %d 条标记至 %@", items.count, dst.lastPathComponent),
                .success
            )
        } catch {
            onToast(error.localizedDescription, .warning)
        }
    }
}
