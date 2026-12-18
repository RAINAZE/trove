import AppKit
import CoreGraphics
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

private typealias ExportSheetMode = BackgroundExportMode

private enum ExportResizePreset: String, CaseIterable, Identifiable {
    case original = "original"
    case px2048 = "2048"
    case px1280 = "1280"
    case px800 = "800"
    case custom = "custom"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .original: return TroveL10n.t("export.resize.original", fallback: "原始尺寸")
        case .px2048: return "2048 px"
        case .px1280: return "1280 px"
        case .px800: return "800 px"
        case .custom: return TroveL10n.t("export.resize.custom", fallback: "自定义")
        }
    }
}

private enum ContactSheetPaper: String, CaseIterable, Identifiable {
    case a4Portrait = "a4Portrait"
    case a4Landscape = "a4Landscape"
    case letterPortrait = "letterPortrait"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .a4Portrait: return TroveL10n.t("export.paper.a4_p", fallback: "A4 纵向")
        case .a4Landscape: return TroveL10n.t("export.paper.a4_l", fallback: "A4 横向")
        case .letterPortrait: return TroveL10n.t("export.paper.letter_p", fallback: "Letter 纵向")
        }
    }

    var pageSizePoints: CGSize {
        switch self {
        case .a4Portrait: return CGSize(width: 595.28, height: 841.89)
        case .a4Landscape: return CGSize(width: 841.89, height: 595.28)
        case .letterPortrait: return CGSize(width: 612.0, height: 792.0)
        }
    }
}

private typealias UnscrubbablePrivacyPolicy = ExportPrivacyPolicy

struct ExportSheet: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var exportController: BackgroundExportController
    @ObservedObject private var cloudHydration: ICloudHydrationManager
    let explicitItemIds: [String]?
    @Environment(\.dismiss) private var dismiss

    init(appState: AppState, explicitItemIds: [String]? = nil) {
        self.appState = appState
        self._exportController = ObservedObject(wrappedValue: appState.exportController)
        self._cloudHydration = ObservedObject(wrappedValue: appState.cloudHydration)
        self.explicitItemIds = explicitItemIds
        self._targetItemIds = ViewState(wrappedValue: OrderedAssetSet(explicitItemIds ?? appState.selectedItemIds()).ids)
    }

    @ViewState private var mode: ExportSheetMode = .files

    // File Export 2.0 state
    @ViewState private var format: ExportFormatOption = .original
    @ViewState private var resizePreset: ExportResizePreset = .original
    @ViewState private var customMaxSizeText: String = "1600"
    @ViewState private var keepOriginalFormatOnResize: Bool = false
    @ViewState private var quality: Double = 88
    @ViewState private var preserveFolders: Bool = false
    @ViewState private var filenameTemplate: String = "{name}"
    @ViewState private var stripEXIF: Bool = false
    @ViewState private var stripGPS: Bool = false
    @ViewState private var stripAIPrompt: Bool = false
    @ViewState private var unscrubbablePrivacyPolicy: UnscrubbablePrivacyPolicy = .undecided
    @ViewState private var colorProfile: ExportColorProfileOption = .preserve
    @ViewState private var overwriteExisting: Bool = false
    @ViewState private var applePhotosVersion: ApplePhotosVersionMode = .edited
    @ViewState private var destinationURL: URL? = ExportSheet.loadDefaultDestination()

    // Presets
    @ViewState private var customPresets: [ExportPreset] = ExportSheet.loadCustomPresets()
    @ViewState private var selectedPresetId: String = ""
    @ViewState private var showSavePresetPrompt: Bool = false
    @ViewState private var newPresetName: String = ""

    // Contact Sheet PDF state
    @ViewState private var contactColumns: Int = 4
    @ViewState private var contactPaper: ContactSheetPaper = .a4Portrait
    @ViewState private var contactTitle: String = ""
    @ViewState private var contactShowFilename: Bool = true
    @ViewState private var contactShowRatingAndDims: Bool = true
    @ViewState private var contactShowExif: Bool = false

    // Detached progress & result forwarded from `appState.exportController`
    private var isExporting: Bool { exportController.isExporting }
    private var exportDoneCount: Int { exportController.doneCount }
    private var exportTotalCount: Int { exportController.totalCount }
    private var currentFileLabel: String { exportController.currentFileLabel }
    private var exportResult: ExportTransformResult? { exportController.exportResult }
    private var lastContactSheetURL: URL? { exportController.lastContactSheetURL }
    private var errorMessage: String? {
        get { exportController.errorMessage }
        nonmutating set { exportController.errorMessage = newValue }
    }

    private static let lastDirDefaultsKey = "trove.export.lastDestinationDir"
    private static let customPresetsDefaultsKey = "trove.export.customPresets"

    private static func loadDefaultDestination() -> URL? {
        if let saved = UserDefaults.standard.string(forKey: lastDirDefaultsKey), !saved.isEmpty {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: saved, isDirectory: &isDir), isDir.boolValue {
                return URL(fileURLWithPath: saved, isDirectory: true)
            }
        }
        return FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
    }

    private static func loadCustomPresets() -> [ExportPreset] {
        guard let data = UserDefaults.standard.data(forKey: customPresetsDefaultsKey),
              let decoded = try? JSONDecoder().decode([ExportPreset].self, from: data)
        else { return [] }
        return decoded
    }

    private func saveCustomPresets(_ list: [ExportPreset]) {
        customPresets = list
        if appState.shouldPersistUserPreferences,
           let data = try? JSONEncoder().encode(list)
        {
            UserDefaults.standard.set(data, forKey: Self.customPresetsDefaultsKey)
        }
    }

    private var allPresets: [ExportPreset] {
        ExportPreset.builtInPresets + customPresets
    }

    @ViewState private var targetItemIds: [String] = []

    private struct SummaryKey: Hashable {
        let handle: ObjectIdentifier?
        let revision: UInt64
        let hidden: Set<String>
    }

    @ViewState private var snapshot: (key: SummaryKey, summary: ExportSourceSummary)?

    private var summaryKey: SummaryKey {
        SummaryKey(handle: appState.libHandle.map(ObjectIdentifier.init), revision: appState.libHandle?.rev ?? 0,
                   hidden: appState.privacyVault.hiddenFolderIds(folderTree: appState.folderTree,
                                                               libraryKey: appState.currentVaultLibraryKey))
    }

    private var summary: ExportSourceSummary {
        guard let snapshot, snapshot.key == summaryKey else { return ExportSourceSummary() }
        return snapshot.summary
    }

    private func loadSummary(_ key: SummaryKey) async {
        guard let lib = appState.libHandle else { return }
        let ids = targetItemIds
        let worker = Task.detached(priority: .userInitiated) {
            try lib.exportSummary(ids: ids, revision: key.revision, hidden: key.hidden)
        }
        do {
            let result = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
            guard !Task.isCancelled, key == summaryKey else { return }
            snapshot = (key, result)
        } catch {
            guard !Task.isCancelled, key == summaryKey else { return }
            errorMessage = error.localizedDescription
        }
    }

    private var resizeEnabled: Bool {
        format != .original || keepOriginalFormatOnResize
    }

    private var resolvedMaxSize: Int? {
        guard resizeEnabled else { return nil }
        switch resizePreset {
        case .original: return nil
        case .px2048: return 2048
        case .px1280: return 1280
        case .px800: return 800
        case .custom:
            let trimmed = customMaxSizeText.trimmingCharacters(in: .whitespacesAndNewlines)
            if let v = Int(trimmed), v > 0 {
                return min(16384, max(16, v))
            }
            return nil
        }
    }

    private var anyPrivacyScrubEnabled: Bool {
        stripEXIF || stripGPS || stripAIPrompt
    }

    private var unscrubbableFormats: [String: Int] {
        guard anyPrivacyScrubEnabled else { return [:] }
        return summary.formats.filter { !BackgroundExportController.isScrubbable(ext: $0.key, format: format) }
    }

    private var unscrubbableExtSummary: String {
        var counts: [String: Int] = [:]
        for (ext, count) in unscrubbableFormats {
            let key = ext.isEmpty ? TroveL10n.t("export.unknown_fmt", fallback: "未知格式") : ext.uppercased()
            counts[key, default: 0] += count
        }
        return counts
            .sorted { a, b in
                if a.value != b.value { return a.value > b.value }
                return a.key < b.key
            }
            .prefix(6)
            .map { "\($0.key) ×\($0.value)" }
            .joined(separator: TroveL10n.t("export.list_sep", fallback: "、"))
    }

    private var isCustomSizeInvalid: Bool {
        guard resizeEnabled && resizePreset == .custom else { return false }
        let trimmed = customMaxSizeText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let v = Int(trimmed), v >= 16, v <= 16384 else { return true }
        return false
    }

    private var canExportFiles: Bool {
        !targetItemIds.isEmpty
            && destinationURL != nil
            && !isExporting
            && !isCustomSizeInvalid
            && !appState.isInPlaceOfflineReadOnly
    }

    private var filenamePreviews: [String] {
        guard let lib = appState.libHandle else { return [] }
        let hidden = appState.privacyVault.hiddenFolderIds(
            folderTree: appState.folderTree, libraryKey: appState.currentVaultLibraryKey
        )
        let entries = summary.samples.prefix(3).map(\.entry)
        guard !entries.isEmpty else { return [] }
        guard let plan = try? lib.exportPlan(entries: entries, revision: lib.rev, hidden: hidden, format: format,
                                             template: filenameTemplate, preserveFolders: false) else { return [] }
        return entries.flatMap { plan.rows[$0.id]?.filenames ?? [] }
    }

    var body: some View {
        let key = summaryKey
        VStack(spacing: 0) {
            headerBar
            Divider()

            if mode == .customer {
                CustomerDeliveryView(app: appState, ids: targetItemIds, params: fileParams) { params in
                    mode = .files
                    exportController.startFileExport(params: params, appState: appState)
                }
                .id(key)
                .id(appState.privacyVault.stateRevision)
            } else if targetItemIds.isEmpty {
                TroveEmptyStateView(
                    TroveL10n.t("export.empty.title", fallback: "未选中可导出的素材"),
                    systemImage: "square.and.arrow.up",
                    description: Text(TroveL10n.t("export.empty.desc", fallback: "请先在画布中选中一个或多个素材，或向暂存架添加素材后再导出。"))
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if appState.isInPlaceOfflineReadOnly {
                            AIWarningBanner(appState.readOnlyReasonMessage)
                        }

                        summaryCard

                        if mode == .files {
                            if appState.isApplePhotosLibrary {
                                applePhotosVersionCard
                            }
                            presetsCard
                            formatAndQualityCard
                            filenameTemplateCard
                            privacyAndColorCard
                            destinationCard
                        } else {
                            contactSheetConfigCard
                        }

                        if let err = errorMessage {
                            AIWarningBanner(err)
                        }

                        if let res = exportResult, mode == .files {
                            resultSummaryCard(res)
                        }

                        if let pdfURL = lastContactSheetURL, mode == .contactSheet {
                            contactSheetResultCard(pdfURL)
                        }
                    }
                    .padding(20)
                }
            }

            if mode != .customer {
                Divider()
                footerBar
            }
        }
        .frame(width: 660, height: 670)
        .task(id: key) { await loadSummary(key) }
        .sheet(isPresented: Binding(
            get: { exportController.pendingDelivery != nil },
            set: { if !$0 { exportController.pendingDelivery = nil } }
        )) {
            DeliveryPreflightView(appState: appState, controller: exportController)
        }
        .onDisappear {
            if exportController.checkingDelivery { exportController.cancelExport() }
        }
        .onAppear {
            if contactTitle.isEmpty {
                contactTitle = TroveL10n.f("export.cs.default_title", fallback: "%@ · 素材联系表", appState.libraryName)
            }
            if exportController.isExporting || exportController.checkingDelivery {
                mode = exportController.activeMode
            } else if targetItemIds.isEmpty {
                mode = .customer
            }
        }
        .troveOnChange(of: format) { _, _ in
            unscrubbablePrivacyPolicy = .undecided
        }
        .troveOnChange(of: stripEXIF) { _, _ in
            unscrubbablePrivacyPolicy = .undecided
        }
        .troveOnChange(of: stripGPS) { _, _ in
            unscrubbablePrivacyPolicy = .undecided
        }
        .troveOnChange(of: stripAIPrompt) { _, _ in
            unscrubbablePrivacyPolicy = .undecided
        }
        .troveOnChange(of: targetItemIds) { _, _ in
            unscrubbablePrivacyPolicy = .undecided
        }
    }

    // MARK: - Header

    private var headerBar: some View {
        ZStack {
            HStack(spacing: 12) {
                Image(systemName: mode == .files ? "square.and.arrow.up" : "doc.richtext")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                    .symbolRenderingMode(.hierarchical)

                Text(TroveL10n.t("export.title.center", fallback: "导出中心"))
                    .font(.headline)

                Spacer()

                Button(
                    isExporting
                        ? TroveL10n.t("action.run_in_background", fallback: "后台继续")
                        : TroveL10n.t("common.close", fallback: "关闭")
                ) {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                .help(
                    isExporting
                        ? TroveL10n.t("export.header.close_bg_help", fallback: "关闭窗口（导出将在后台继续运行）")
                        : TroveL10n.t("common.close", fallback: "关闭")
                )
            }

            Picker(TroveL10n.t("export.mode.label", fallback: "导出模式"), selection: $mode) {
                ForEach(ExportSheetMode.allCases) { m in
                    Text(m.label).tag(m)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .fixedSize()
            .disabled(isExporting || exportController.checkingDelivery)
            .accessibilityLabel(TroveL10n.t("export.mode.label", fallback: "导出模式"))
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    // MARK: - Summary Card

    private var summaryCard: some View {
        let previewBriefs = summary.samples
        let estimatedSourceBytes = summary.bytes
        return AISurfaceCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Text(TroveL10n.t("export.summary.title", fallback: "待导出素材"))
                        .font(.subheadline.weight(.semibold))
                    AIStatusBadge(TroveL10n.f("export.summary.count", fallback: "%@ 项", TroveFormat.count(targetItemIds.count)), style: .accent)
                    if estimatedSourceBytes > 0 {
                        AIStatusBadge(TroveL10n.f("export.summary.size", fallback: "原文件约 %@", TroveFormat.bytes(estimatedSourceBytes)), style: .neutral)
                    }
                    Spacer()
                }

                Text(TroveL10n.f("delivery.selected", fallback: "已固定 %d 项及其顺序，导出期间更改选区不会影响本次任务。", targetItemIds.count)).font(.caption).foregroundStyle(.secondary)
                if appState.supportsCloudHydration {
                    let cloudOnlyIds = targetItemIds.filter { appState.cloudResidency(forItemId: $0).isCloudOnly }
                    if !cloudOnlyIds.isEmpty {
                        HStack(spacing: 7) {
                            Image(systemName: "icloud.and.arrow.down")
                                .font(.caption)
                                .foregroundStyle(Color.accentColor)
                            Text(TroveL10n.f("delivery.downloadHint", fallback: "%d 项仅在云端，可在预检中下载。", cloudOnlyIds.count))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 6)
                        .background(Color.accentColor.opacity(0.09), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    }
                }

                if !previewBriefs.isEmpty {
                    HStack(spacing: 6) {
                        ForEach(previewBriefs, id: \.entry.id) { brief in
                            AsyncItemThumbnailView(itemId: brief.entry.id, path: brief.thumbnail, maxPixel: 96)
                                .frame(width: 40, height: 40)
                                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5)
                                )
                                .help(brief.name)
                        }
                        if targetItemIds.count > previewBriefs.count {
                            Text("+\(targetItemIds.count - previewBriefs.count)")
                                .font(.caption.monospacedDigit().weight(.medium))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 4)
                                .frame(minWidth: 40, minHeight: 40)
                                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        }
                        Spacer()
                    }
                }
            }
        }
    }

    // MARK: - Apple Photos Version Card

    private var applePhotosVersionCard: some View {
        AISurfaceCard {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: "photo.on.rectangle.angled")
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                    AISectionHeader(TroveL10n.t("apple_photos.export.version_title", fallback: "Apple 照片导出版本"))
                    Spacer()
                    Picker(
                        TroveL10n.t("apple_photos.export.version_title", fallback: "Apple 照片导出版本"),
                        selection: $applePhotosVersion
                    ) {
                        ForEach(ApplePhotosVersionMode.allCases) { ver in
                            Text(ver.shortLabel).tag(ver)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 170)
                    .disabled(isExporting)
                }
                Text(applePhotosVersion.description)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: - Presets Card

    private func commitInlineSavePreset() {
        let clean = newPresetName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        let preset = currentAsPreset(id: "usr_\(UUID().uuidString.prefix(8))", name: clean)
        saveCustomPresets(customPresets + [preset])
        selectedPresetId = preset.id
        newPresetName = ""
        showSavePresetPrompt = false
    }

    private var presetsCard: some View {
        AISurfaceCard {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    AISectionHeader(TroveL10n.t("export.preset.title", fallback: "导出预设"))
                    Spacer()
                    Button {
                        newPresetName = ""
                        showSavePresetPrompt = true
                    } label: {
                        Label(TroveL10n.t("export.preset.add", fallback: "存为预设…"), systemImage: "plus")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .disabled(isExporting || showSavePresetPrompt)
                }

                if showSavePresetPrompt {
                    HStack(spacing: 8) {
                        TextField(
                            TroveL10n.t("export.preset.save_ph", fallback: "预设名称（如：社媒竖图去定位）"),
                            text: $newPresetName
                        )
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)
                        .onSubmit { commitInlineSavePreset() }
                        .onExitCommand {
                            showSavePresetPrompt = false
                            newPresetName = ""
                        }

                        Button(TroveL10n.t("common.cancel", fallback: "取消")) {
                            showSavePresetPrompt = false
                            newPresetName = ""
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        Button(TroveL10n.t("export.preset.save_btn", fallback: "保存预设")) {
                            commitInlineSavePreset()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(newPresetName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(allPresets) { preset in
                            let isActive = selectedPresetId == preset.id
                            let isCustom = customPresets.contains(where: { $0.id == preset.id })
                            HStack(spacing: 4) {
                                Button {
                                    applyPreset(preset)
                                } label: {
                                    Text(presetDisplayName(preset))
                                        .font(.caption.weight(isActive ? .semibold : .regular))
                                        .foregroundStyle(isActive ? Color.accentColor : Color.primary)
                                }
                                .buttonStyle(.plain)

                                if isCustom {
                                    let deletePresetLabel = TroveL10n.t("export.preset.delete_help", fallback: "删除自定义预设")
                                    Button(role: .destructive) {
                                        saveCustomPresets(customPresets.filter { $0.id != preset.id })
                                        if selectedPresetId == preset.id { selectedPresetId = "" }
                                    } label: {
                                        Image(systemName: "xmark")
                                            .font(.system(size: 8.5, weight: .bold))
                                            .foregroundStyle(.secondary)
                                            .frame(minWidth: 24, minHeight: 24)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel(deletePresetLabel)
                                    .help(deletePresetLabel)
                                }
                            }
                            .padding(.leading, 8)
                            .padding(.trailing, isCustom ? 2 : 8)
                            .padding(.vertical, isCustom ? 0 : 4)
                            .frame(minHeight: 24)
                            .background(
                                isActive ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.055),
                                in: Capsule()
                            )
                            .overlay(
                                Capsule().strokeBorder(
                                    isActive ? Color.accentColor.opacity(0.4) : Color.primary.opacity(0.10),
                                    lineWidth: 0.6
                                )
                            )
                        }
                    }
                }
            }
        }
    }

    // MARK: - Format & Transform Settings

    private var formatAndQualityCard: some View {
        AISurfaceCard {
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 6) {
                    AISectionHeader(TroveL10n.t("export.fmt.title", fallback: "输出格式"))
                    Picker(TroveL10n.t("export.fmt.title", fallback: "输出格式"), selection: $format) {
                        ForEach(ExportFormatOption.allCases) { opt in
                            Text(formatShortLabel(opt)).tag(opt)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .accessibilityLabel(TroveL10n.t("export.fmt.a11y", fallback: "选择输出图像格式"))

                    if format == .original {
                        Toggle(TroveL10n.t("export.fmt.keep_orig_resize", fallback: "缩放时保持原格式（JPEG/PNG/HEIC/WebP 原地缩放，非图像原样复制）"), isOn: $keepOriginalFormatOnResize)
                            .toggleStyle(.checkbox)
                            .font(.caption)
                    } else {
                        Text(formatDescription(format))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }

                AISurfaceDivider(inset: 0)

                VStack(alignment: .leading, spacing: 8) {
                    AISectionHeader(
                        TroveL10n.t("export.resize.title", fallback: "长边尺寸限制"),
                        subtitle: resizeEnabled
                            ? TroveL10n.t("export.resize.sub_on", fallback: "超过设定值时按原比例缩小，不放大")
                            : TroveL10n.t("export.resize.sub_off", fallback: "勾选「缩放时保持原格式」或选择目标格式以启用缩放")
                    )

                    Picker(TroveL10n.t("export.resize.title", fallback: "长边尺寸限制"), selection: $resizePreset) {
                        ForEach(ExportResizePreset.allCases) { preset in
                            Text(preset.label).tag(preset)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .disabled(!resizeEnabled)

                    if resizePreset == .custom && resizeEnabled {
                        HStack(spacing: 8) {
                            Text(TroveL10n.t("export.resize.custom_label", fallback: "自定义长边像素"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            TextField(TroveL10n.t("export.resize.custom_ph", fallback: "例如 1600"), text: $customMaxSizeText)
                                .textFieldStyle(.roundedBorder)
                                .controlSize(.small)
                                .frame(width: 110)
                            Text(TroveL10n.t("export.resize.custom_range", fallback: "px（范围 16–16384）"))
                                .font(.caption2)
                                .foregroundStyle(isCustomSizeInvalid ? Color.red : Color.secondary)
                            Spacer()
                        }
                    }
                }
                .opacity(resizeEnabled ? 1.0 : 0.55)

                if format.supportsQuality || (format == .original && keepOriginalFormatOnResize) {
                    AISurfaceDivider(inset: 0)
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(TroveL10n.t("export.quality.title", fallback: "有损图像画质"))
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text("\(Int(quality.rounded()))%")
                                .font(.caption.monospacedDigit().weight(.semibold))
                                .foregroundStyle(Color.accentColor)
                        }
                        Slider(value: $quality, in: 10...100, step: 1)
                            .controlSize(.small)
                            .accessibilityLabel(TroveL10n.t("export.quality.title", fallback: "有损图像画质"))
                            .accessibilityValue("\(Int(quality.rounded()))%")
                    }
                }

                AISurfaceDivider(inset: 0)

                HStack(spacing: 18) {
                    Toggle(TroveL10n.t("export.opt.preserve_folders", fallback: "保留文件夹层级结构"), isOn: $preserveFolders)
                        .toggleStyle(.checkbox)
                        .font(.callout)
                    Toggle(TroveL10n.t("export.opt.overwrite", fallback: "覆盖同名文件"), isOn: $overwriteExisting)
                        .toggleStyle(.checkbox)
                        .font(.callout)
                }
            }
        }
    }

    // MARK: - Filename Template Card

    private var filenameTemplateCard: some View {
        let tokens = ["{name}", "{date}", "{camera}", "{seq}", "{w}x{h}", "{id}"]
        return AISurfaceCard {
            VStack(alignment: .leading, spacing: 8) {
                AISectionHeader(
                    TroveL10n.t("export.tpl.title", fallback: "文件名模板"),
                    subtitle: TroveL10n.t("export.tpl.sub", fallback: "自动生成规范交付文件名")
                )

                TextField("{name}", text: $filenameTemplate)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .accessibilityLabel(TroveL10n.t("export.tpl.title", fallback: "文件名模板"))

                HStack(spacing: 5) {
                    ForEach(tokens, id: \.self) { tok in
                        Button(tok) {
                            let trimmed = filenameTemplate.trimmingCharacters(in: .whitespaces)
                            if trimmed.isEmpty {
                                filenameTemplate = tok
                            } else if trimmed.hasSuffix("_") || trimmed.hasSuffix("-") || trimmed.hasSuffix("/") {
                                filenameTemplate += tok
                            } else {
                                filenameTemplate += "_\(tok)"
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                    Spacer()
                    if filenameTemplate != "{name}" {
                        Button(TroveL10n.t("action.reset", fallback: "重置")) { filenameTemplate = "{name}" }
                            .buttonStyle(.borderless)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                let previews = filenamePreviews
                if !previews.isEmpty {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(TroveL10n.t("export.tpl.preview", fallback: "命名预览："))
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                        ForEach(Array(previews.enumerated()), id: \.offset) { _, preview in
                            Text("• \(preview)")
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Privacy Scrubbing & Color Profile Card

    private var privacyAndColorCard: some View {
        let anyPrivacy = anyPrivacyScrubEnabled
        let blocked = unscrubbableFormats
        let unscrubbableCount = blocked.values.reduce(0, +)
        let convertibleCount = blocked.filter { BackgroundExportController.isConvertibleBySwitchingFormat(ext: $0.key) }
            .values.reduce(0, +)
        let scrubbableCount = summary.count - unscrubbableCount
        return AISurfaceCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    AISectionHeader(
                        TroveL10n.t("export.privacy.title", fallback: "隐私脱敏与色域管理"),
                        subtitle: TroveL10n.t("export.privacy.sub", fallback: "公开发布前一键清除敏感元数据")
                    )
                    Spacer()
                    Button(anyPrivacy
                        ? TroveL10n.t("export.privacy.clear_off", fallback: "取消脱敏")
                        : TroveL10n.t("export.privacy.strip_all", fallback: "一键全清隐私")) {
                        let next = !anyPrivacy
                        stripEXIF = next
                        stripGPS = next
                        stripAIPrompt = next
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }

                HStack(spacing: 16) {
                    Toggle(TroveL10n.t("export.privacy.exif", fallback: "剥离 EXIF 拍摄信息"), isOn: $stripEXIF)
                        .toggleStyle(.checkbox)
                        .font(.caption)
                    Toggle(TroveL10n.t("export.privacy.gps", fallback: "剥离 GPS 地理位置"), isOn: $stripGPS)
                        .toggleStyle(.checkbox)
                        .font(.caption)
                    Toggle(TroveL10n.t("export.privacy.ai", fallback: "剥离 AI Prompt / 工作流"), isOn: $stripAIPrompt)
                        .toggleStyle(.checkbox)
                        .font(.caption)
                }

                if anyPrivacy && unscrubbableCount > 0 {
                    unscrubbablePrivacyWarningBanner(
                        unscrubbableCount: unscrubbableCount,
                        convertibleCount: convertibleCount,
                        scrubbableCount: scrubbableCount
                    )
                }

                AISurfaceDivider(inset: 0)

                HStack {
                    Text(TroveL10n.t("export.color.title", fallback: "输出色彩配置文件"))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Picker(TroveL10n.t("export.color.title", fallback: "输出色彩配置文件"), selection: $colorProfile) {
                        ForEach(ExportColorProfileOption.allCases) { opt in
                            Text(colorProfileLabel(opt)).tag(opt)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 190)
                    .accessibilityLabel(TroveL10n.t("export.color.title", fallback: "输出色彩配置文件"))
                }
            }
        }
    }

    private func unscrubbablePrivacyWarningBanner(
        unscrubbableCount: Int,
        convertibleCount: Int,
        scrubbableCount: Int
    ) -> some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.shield.fill")
                    .font(.subheadline)
                    .foregroundStyle(Color.orange)
                VStack(alignment: .leading, spacing: 3) {
                    Text(TroveL10n.f("export.privacy.block_title", fallback: "隐私保护拦截：%d 个所选文件在当前格式下无法剥离 GPS/EXIF 元数据", unscrubbableCount))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text(format == .original
                        ? TroveL10n.f("export.privacy.block_orig", fallback: "涉及格式：%@。RAW（DNG/CR3/ARW/NEF/RAF/ORF/RW2）、视频（MP4/MOV/MKV/WebM/AVI）、AVIF、JXL、GIF 等在「原图」模式下无法清除元数据，已阻止静默导出。", unscrubbableExtSummary)
                        : TroveL10n.f("export.privacy.block_transcode", fallback: "涉及格式：%@。视频与非图像格式无法通过 ImageIO 转码剥离元数据，已阻止静默导出。", unscrubbableExtSummary))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if format == .original && convertibleCount > 0 {
                HStack(spacing: 6) {
                    Text(TroveL10n.f("export.privacy.convert_hint", fallback: "转码脱敏（可处理 %d 项）：", convertibleCount))
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                    Button(TroveL10n.t("export.privacy.to_jpeg", fallback: "转为 JPEG")) { format = .jpeg }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    Button(TroveL10n.t("export.privacy.to_png", fallback: "转为 PNG")) { format = .png }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    Button(TroveL10n.t("export.privacy.to_heic", fallback: "转为 HEIC")) { format = .heic }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                }
            }

            VStack(alignment: .leading, spacing: 5) {
                if scrubbableCount > 0 {
                    Button {
                        unscrubbablePrivacyPolicy = (unscrubbablePrivacyPolicy == .skipUnsupported) ? .undecided : .skipUnsupported
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: unscrubbablePrivacyPolicy == .skipUnsupported ? "checkmark.circle.fill" : "circle")
                                .font(.caption)
                                .foregroundStyle(unscrubbablePrivacyPolicy == .skipUnsupported ? Color.accentColor : Color.secondary)
                            Text(TroveL10n.f("export.privacy.opt_skip", fallback: "跳过这 %d 个不可脱敏文件，仅导出其余 %d 个已脱敏项", unscrubbableCount, scrubbableCount))
                                .font(.caption2)
                                .foregroundStyle(.primary)
                        }
                    }
                    .buttonStyle(.plain)
                }

                Button {
                    unscrubbablePrivacyPolicy = (unscrubbablePrivacyPolicy == .allowUnstripped) ? .undecided : .allowUnstripped
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: unscrubbablePrivacyPolicy == .allowUnstripped ? "checkmark.circle.fill" : "circle")
                            .font(.caption)
                            .foregroundStyle(unscrubbablePrivacyPolicy == .allowUnstripped ? Color.orange : Color.secondary)
                        Text(TroveL10n.f("export.privacy.opt_allow", fallback: "确认风险，仍原样导出这 %d 个未脱敏原文件（可能含 GPS/EXIF）", unscrubbableCount))
                            .font(.caption2)
                            .foregroundStyle(.primary)
                    }
                }
                .buttonStyle(.plain)
            }
        }
        .padding(10)
        .background(Color.orange.opacity(0.11), in: shape)
        .overlay(shape.strokeBorder(Color.orange.opacity(0.42), lineWidth: 0.8))
    }

    // MARK: - Contact Sheet PDF Configuration Card

    private var contactSheetConfigCard: some View {
        AISurfaceCard {
            VStack(alignment: .leading, spacing: 12) {
                AISectionHeader(TroveL10n.t("export.cs.title", fallback: "联系表 PDF 排版"))

                LabeledContent {
                    TextField(TroveL10n.t("export.cs.header_ph", fallback: "例如：人物样片初选"), text: $contactTitle)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)
                } label: {
                    Text(TroveL10n.t("export.cs.header", fallback: "页眉标题"))
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                }

                HStack(spacing: 16) {
                    HStack(spacing: 8) {
                        Text(TroveL10n.t("export.cs.cols", fallback: "每行列数"))
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                        Picker(TroveL10n.t("export.cs.cols", fallback: "每行列数"), selection: $contactColumns) {
                            Text(TroveL10n.f("export.cs.col_n", fallback: "%d 列", 3)).tag(3)
                            Text(TroveL10n.f("export.cs.col_n", fallback: "%d 列", 4)).tag(4)
                            Text(TroveL10n.f("export.cs.col_n", fallback: "%d 列", 5)).tag(5)
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .frame(width: 170)
                    }

                    HStack(spacing: 8) {
                        Text(TroveL10n.t("export.cs.paper", fallback: "纸张尺寸"))
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                        Picker(TroveL10n.t("export.cs.paper", fallback: "纸张尺寸"), selection: $contactPaper) {
                            ForEach(ContactSheetPaper.allCases) { p in
                                Text(p.label).tag(p)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 145)
                    }
                }

                AISurfaceDivider(inset: 0)

                HStack(spacing: 16) {
                    Toggle(TroveL10n.t("export.cs.show_name", fallback: "显示文件名"), isOn: $contactShowFilename)
                        .toggleStyle(.checkbox)
                        .font(.caption)
                    Toggle(TroveL10n.t("export.cs.show_meta", fallback: "显示评分与分辨率"), isOn: $contactShowRatingAndDims)
                        .toggleStyle(.checkbox)
                        .font(.caption)
                    Toggle(TroveL10n.t("export.cs.show_exif", fallback: "显示 EXIF 摘要"), isOn: $contactShowExif)
                        .toggleStyle(.checkbox)
                        .font(.caption)
                }

                let perPage = contactColumns * (contactPaper == .a4Landscape ? 3 : 4)
                let estPages = max(1, Int(ceil(Double(targetItemIds.count) / Double(max(1, perPage)))))
                Text(TroveL10n.f("export.cs.est_pages", fallback: "预计生成 %d 页 PDF（每页最多 %d 张缩略图）", estPages, perPage))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func contactSheetResultCard(_ url: URL) -> some View {
        AISurfaceCard {
            HStack(spacing: 10) {
                let partial = exportController.lastDelivery?.entries.contains { $0.status != .success } ?? false
                Image(systemName: partial ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                    .foregroundStyle(partial ? Color.orange : Color.green)
                VStack(alignment: .leading, spacing: 2) {
                    Text(partial ? TroveL10n.t("delivery.partialResult", fallback: "部分导出") : TroveL10n.t("export.cs.done", fallback: "联系表 PDF 已生成"))
                        .font(.subheadline.weight(.semibold))
                    Text(url.path)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer()
                Button(TroveL10n.t("export.cs.open_pdf", fallback: "打开 PDF")) {
                    NSWorkspace.shared.open(url)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                Button(TroveL10n.t("common.reveal_finder", fallback: "在 Finder 中显示")) {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
    }

    // MARK: - Destination Card

    private var destinationCard: some View {
        AISurfaceCard {
            VStack(alignment: .leading, spacing: 8) {
                AISectionHeader(TroveL10n.t("export.dest.title", fallback: "目标目录"))
                HStack(spacing: 10) {
                    Image(systemName: "folder.fill")
                        .font(.subheadline)
                        .foregroundStyle(Color.accentColor)

                    if let url = destinationURL {
                        Text(url.path)
                            .font(.caption.monospaced())
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                            .truncationMode(.middle)
                    } else {
                        Text(TroveL10n.t("export.dest.none", fallback: "尚未选择导出目录"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Spacer(minLength: 6)

                    Button(TroveL10n.t("export.dest.choose", fallback: "选择目录…")) {
                        chooseDestinationDirectory()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(isExporting)
                }
            }
        }
    }

    // MARK: - Result Summary Card

    private func resultSummaryCard(_ res: ExportTransformResult) -> some View {
        let allGood = res.failedCount == 0 && res.skippedCount == 0 && res.exportedCount > 0
        return AISurfaceCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: allGood ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(allGood ? Color.green : Color.orange)
                    Text(allGood ? TroveL10n.t("export.res.title", fallback: "导出完成") : TroveL10n.t("delivery.partialResult", fallback: "部分导出"))
                        .font(.subheadline.weight(.semibold))
                    AIStatusBadge(TroveL10n.f("export.res.ok", fallback: "成功 %d 项", res.exportedCount), style: res.exportedCount > 0 ? .active : .neutral)
                    if res.failedCount > 0 {
                        AIStatusBadge(TroveL10n.f("export.res.failed", fallback: "失败 %d", res.failedCount), style: .warning)
                    }
                    if res.skippedCount > 0 {
                        AIStatusBadge(TroveL10n.f("export.res.skipped", fallback: "跳过 %d", res.skippedCount), style: .neutral)
                    }
                    if res.totalBytes > 0 {
                        Text(TroveFormat.bytesU64(res.totalBytes))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button {
                        revealExportResultInFinder(res)
                    } label: {
                        Label(TroveL10n.t("common.reveal_finder", fallback: "在 Finder 中显示"), systemImage: "folder")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                if !res.files.isEmpty {
                    Text(TroveL10n.f("delivery.files", fallback: "%d 个文件", res.files.count)).font(.caption)
                }
                if !res.items.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(res.items.prefix(5)) { item in
                            HStack(spacing: 8) {
                                Text(item.name)
                                    .font(.caption)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer(minLength: 4)
                                if item.dstWidth > 0 && item.dstHeight > 0 {
                                    Text("\(item.dstWidth)×\(item.dstHeight)")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                                Text(TroveFormat.bytesU64(item.bytes))
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.tertiary)
                            }
                        }
                        if res.items.count > 5 {
                            Text(TroveL10n.f("export.res.more", fallback: "以及其余 %d 个导出文件…", res.items.count - 5))
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                    }
                }

                if !res.notes.isEmpty {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(res.notes.prefix(3), id: \.self) { note in
                            Text("• \(note)")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                if !res.errors.isEmpty {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(res.errors.prefix(3), id: \.self) { err in
                            Text("• \(err)")
                                .font(.caption2)
                                .foregroundStyle(.orange)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Footer (Progress + Cancel + Action)

    private var footerBar: some View {
        HStack(spacing: 10) {
            if exportController.checkingDelivery {
                ProgressView().controlSize(.small)
                Text(TroveL10n.t("delivery.active", fallback: "提取并检查来源…")).font(.caption)
            } else if isExporting {
                ProgressView(
                    value: exportTotalCount > 0 ? Double(exportDoneCount) / Double(exportTotalCount) : 0
                )
                .progressViewStyle(.linear)
                .frame(width: 140)
                Text("\(exportDoneCount)/\(exportTotalCount) \(currentFileLabel)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            } else if let receipt = exportController.lastDelivery {
                Text(TroveL10n.f("delivery.done", fallback: "已完成 %d 项，未完成 %d 项", receipt.entries.filter { $0.status == .success }.count, receipt.entries.filter { $0.status != .success }.count))
                    .font(.caption).lineLimit(1)
                Button(TroveL10n.t("delivery.receipt", fallback: "查看逐项结果")) {
                    dismiss()
                    appState.workbench.panel = .tasks
                }.controlSize(.small)
                if receipt.needsAttention {
                    Button(TroveL10n.t("delivery.retry", fallback: "重试未完成项")) { appState.retryDelivery(receipt) }.controlSize(.small)
                }
            } else if mode == .files, let res = exportResult {
                Text(TroveL10n.f("export.footer.saved_to", fallback: "已输出至 %@", URL(fileURLWithPath: res.outDir).lastPathComponent))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            } else if mode == .files && !targetItemIds.isEmpty {
                liveOutputSummaryView
            }

            Spacer()

            if exportController.checkingDelivery {
                Button(TroveL10n.t("common.cancel", fallback: "取消")) { exportController.cancelExport() }
            } else if isExporting {
                Button(TroveL10n.t("export.footer.cancel", fallback: "取消导出"), role: .destructive) {
                    exportController.cancelExport()
                }
                .buttonStyle(.bordered)

                Button(TroveL10n.t("action.run_in_background", fallback: "后台继续")) {
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
            } else if mode == .files {
                if let res = exportResult {
                    Button(TroveL10n.t("common.reveal_finder", fallback: "在 Finder 中显示")) {
                        revealExportResultInFinder(res)
                    }
                    .buttonStyle(.bordered)
                }

                Button(TroveL10n.f("delivery.preview", fallback: "预检并导出 (%d)", targetItemIds.count)) {
                    runProFileExport()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!canExportFiles)
            } else {
                Button(TroveL10n.f("export.footer.cs_start", fallback: "导出联系表 PDF (%d)…", targetItemIds.count)) {
                    runContactSheetPDFExport()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(targetItemIds.isEmpty || appState.isInPlaceOfflineReadOnly)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    // MARK: - Live Output Summary (I8)

    @ViewBuilder
    private var liveOutputSummaryView: some View {
        let convertibleCount = summary.formats.filter { BackgroundExportController.transcodeConvertibleImageExts.contains($0.key) }
            .values.reduce(0, +)
        let passthroughCount = max(0, summary.count - convertibleCount)
        let isTranscoding = (format != .original) || resizeEnabled || anyPrivacyScrubEnabled || (colorProfile != .preserve)
        let formatBadge: String = {
            if format == .original {
                return resizeEnabled ? TroveL10n.t("export.live.orig_resized", fallback: "原格式缩图") : TroveL10n.t("export.fmt.original", fallback: "原图直出")
            }
            if let maxPx = resolvedMaxSize {
                return "\(format.shortLabel) ≤\(maxPx)px"
            }
            return format.shortLabel
        }()
        let privacyParts: [String] = [
            stripEXIF ? "EXIF" : nil,
            stripGPS ? "GPS" : nil,
            stripAIPrompt ? "AI" : nil,
        ].compactMap { $0 }

        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                if isTranscoding && passthroughCount > 0 {
                    Image(systemName: "info.circle.fill")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                    Text(
                        TroveL10n.f(
                            "export.live.mixed_breakdown",
                            fallback: "%1$lld 项转码 (%2$@) · %3$lld 项非图片原样拷贝",
                            convertibleCount,
                            formatBadge,
                            passthroughCount
                        )
                    )
                    .font(.caption)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                } else {
                    Text(
                        TroveL10n.f(
                            "export.live.uniform_breakdown",
                            fallback: "%1$lld 项 · %2$@ · %3$@",
                            targetItemIds.count,
                            formatBadge,
                            colorProfile.label
                        )
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                }
            }
            if !privacyParts.isEmpty {
                Text(
                    TroveL10n.f(
                        "export.live.privacy_scrub",
                        fallback: "导出时清除：%@",
                        privacyParts.joined(separator: " / ")
                    )
                )
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
        }
    }

    // MARK: - Helpers

    private func formatShortLabel(_ opt: ExportFormatOption) -> String {
        switch opt {
        case .original: return TroveL10n.t("export.fmt.original", fallback: "原图")
        case .jpeg, .png, .webp, .heic: return opt.shortLabel
        }
    }

    private func colorProfileLabel(_ opt: ExportColorProfileOption) -> String {
        switch opt {
        case .preserve: return TroveL10n.t("export.color.preserve", fallback: "保留原色域")
        case .srgb: return TroveL10n.t("export.color.srgb", fallback: "转换至 sRGB")
        case .displayP3: return TroveL10n.t("export.color.p3", fallback: "转换至 Display P3")
        }
    }

    private func presetDisplayName(_ preset: ExportPreset) -> String {
        switch preset.id {
        case "web_share_clean":
            return TroveL10n.t("export.preset.web_share", fallback: "社媒安全分享 (WebP · 去隐私)")
        case "print_p3_full":
            return TroveL10n.t("export.preset.print_p3", fallback: "印刷/展示高画质 (JPEG 95 · P3)")
        case "client_proof_resize":
            return TroveL10n.t("export.preset.client_proof", fallback: "客户审片小样 (原格式缩图 1600 px)")
        default:
            return preset.name
        }
    }

    private func formatDescription(_ opt: ExportFormatOption) -> String {
        switch opt {
        case .original: return TroveL10n.t("export.fmt.desc_orig", fallback: "直接拷贝原始文件（含视频、RAW、PSD、PDF 等全格式），零重编码损耗。")
        case .jpeg: return TroveL10n.t("export.fmt.desc_jpeg", fallback: "通用高兼容有损格式，适合分享与网页发布（非图片文件自动回退原文件拷贝）。")
        case .png: return TroveL10n.t("export.fmt.desc_png", fallback: "无损压缩格式，完整保留透明通道与锐利边缘。")
        case .webp: return TroveL10n.t("export.fmt.desc_webp", fallback: "现代高压缩比格式，适合 Web 交付。")
        case .heic: return TroveL10n.t("export.fmt.desc_heic", fallback: "Apple 原生高效图像格式，同等画质下体积更小。")
        }
    }

    private func applyPreset(_ preset: ExportPreset) {
        selectedPresetId = preset.id
        switch preset.format.lowercased() {
        case "jpg", "jpeg": format = .jpeg
        case "png": format = .png
        case "webp": format = .webp
        case "heic": format = .heic
        default: format = .original
        }
        quality = Double(max(10, min(100, preset.quality)))
        keepOriginalFormatOnResize = preset.keepOriginalFormatOnResize
        if preset.maxEdge <= 0 {
            resizePreset = .original
        } else if preset.maxEdge == 2048 {
            resizePreset = .px2048
        } else if preset.maxEdge == 1280 {
            resizePreset = .px1280
        } else if preset.maxEdge == 800 {
            resizePreset = .px800
        } else {
            resizePreset = .custom
            customMaxSizeText = "\(preset.maxEdge)"
        }
        filenameTemplate = preset.filenameTemplate.isEmpty ? "{name}" : preset.filenameTemplate
        stripEXIF = preset.stripEXIF
        stripGPS = preset.stripGPS
        stripAIPrompt = preset.stripAIPrompt
        colorProfile = preset.colorProfile
        overwriteExisting = preset.overwrite
    }

    private func currentAsPreset(id: String, name: String) -> ExportPreset {
        ExportPreset(
            id: id,
            name: name,
            format: format.rawValue,
            quality: Int(quality.rounded()),
            maxEdge: resolvedMaxSize ?? 0,
            keepOriginalFormatOnResize: keepOriginalFormatOnResize,
            filenameTemplate: filenameTemplate,
            stripEXIF: stripEXIF,
            stripGPS: stripGPS,
            stripAIPrompt: stripAIPrompt,
            colorProfile: colorProfile,
            overwrite: overwriteExisting
        )
    }

    private func chooseDestinationDirectory() {
        if let url = TroveFilePanel.chooseDirectory(
            message: TroveL10n.t("export.panel.dest_msg", fallback: "选择用于保存导出素材的目标文件夹"),
            prompt: TroveL10n.t("export.panel.dest_prompt", fallback: "选择导出目录"),
            initialDirectory: destinationURL
        ) {
            destinationURL = url
            if appState.shouldPersistUserPreferences {
                UserDefaults.standard.set(url.path, forKey: Self.lastDirDefaultsKey)
            }
        }
    }

    // MARK: - Pro File Export 2.0 & Contact Sheet PDF Delegation (Detached via `exportController`)

    private func runProFileExport() {
        guard let params = fileParams else { return }
        exportController.startFileExport(params: params, appState: appState)
    }

    private var fileParams: BackgroundExportController.FileExportParams? {
        guard let outDir = destinationURL, !isCustomSizeInvalid else { return nil }
        return BackgroundExportController.FileExportParams(
            outDir: outDir,
            targetItemIds: targetItemIds,
            explicitItemIds: explicitItemIds,
            format: format,
            maxEdge: resolvedMaxSize,
            keepOriginalFormatOnResize: keepOriginalFormatOnResize,
            qualityPercent: quality,
            preserveFolders: preserveFolders,
            filenameTemplate: filenameTemplate,
            stripEXIF: stripEXIF,
            stripGPS: stripGPS,
            stripAIPrompt: stripAIPrompt,
            privacyPolicy: unscrubbablePrivacyPolicy,
            colorProfile: colorProfile,
            overwriteExisting: overwriteExisting,
            applePhotosVersion: applePhotosVersion
        )
    }

    private func runContactSheetPDFExport() {
        guard appState.libHandle != nil, !targetItemIds.isEmpty else { return }
        let safeTitle = (contactTitle.isEmpty ? appState.libraryName : contactTitle)
            .replacingOccurrences(of: "/", with: "_")
        guard let pdfURL = TroveFilePanel.saveFile(
            title: TroveL10n.t("export.cs.panel_title", fallback: "导出联系表 PDF"),
            defaultName: "\(safeTitle).pdf",
            allowedContentTypes: [.pdf]
        ) else { return }

        let libPathSnap = appState.libraryPath
        if !libPathSnap.isEmpty && ImportPipelineController.isSameOrInsideLibrary(pdfURL, libraryPath: libPathSnap) {
            errorMessage = TroveL10n.t("export.cs.err_inside_lib", fallback: "联系表 PDF 不能保存在当前资源库目录内")
            return
        }

        let request = DeliveryRequest.PDF(
            ids: targetItemIds, url: pdfURL, pageSize: contactPaper.pageSizePoints, columns: contactColumns,
            title: contactTitle.isEmpty ? appState.libraryName : contactTitle, showFilename: contactShowFilename,
            showRatingAndDims: contactShowRatingAndDims, showExif: contactShowExif
        )
        exportController.prepareDelivery(.contactSheet(request), appState: appState)
    }

    private func revealExportResultInFinder(_ res: ExportTransformResult) {
        let fm = FileManager.default
        let fileURLs: [URL] = res.files.prefix(20).compactMap { p in
            let url = p.hasPrefix("/")
                ? URL(fileURLWithPath: p)
                : URL(fileURLWithPath: res.outDir).appendingPathComponent(p)
            return fm.fileExists(atPath: url.path) ? url : nil
        }
        if !fileURLs.isEmpty {
            NSWorkspace.shared.activateFileViewerSelecting(fileURLs)
        } else {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: res.outDir)])
        }
    }
}
