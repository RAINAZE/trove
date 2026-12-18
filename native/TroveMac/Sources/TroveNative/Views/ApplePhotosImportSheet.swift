import SwiftUI

// MARK: - Phase 1: Zero-Copy Apple Photos Mount Wizard Tab

/// Embedded tab inside `LibrarySetupWizardSheet` for mounting the local macOS Photos / iCloud Photos
/// library in zero-copy, read-only, zero-background-download mode.
struct ApplePhotosMountWizardView: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var libraryOps: LibraryOperationsController
    @ObservedObject private var photosSync: ApplePhotosSyncCoordinator
    let onDismiss: () -> Void

    init(appState: AppState, onDismiss: @escaping () -> Void) {
        self.appState = appState
        self._libraryOps = ObservedObject(wrappedValue: appState.libraryOps)
        self._photosSync = ObservedObject(wrappedValue: appState.applePhotosSync)
        self.onDismiss = onDismiss
    }

    @ViewState private var authState: ApplePhotosAuthState = ApplePhotosBridge.shared.currentAuthState()
    @ViewState private var displayName: String = TroveL10n.t("apple_photos.default_name", fallback: "Apple 照片")
    @ViewState private var preflightSummary: ApplePhotosLibrarySnapshotSummary? = nil
    @ViewState private var isLoadingPreflight: Bool = false

    private var isMounting: Bool { libraryOps.isMountingApplePhotos }
    private var mountError: String? { libraryOps.mountApplePhotosError }
    private var mountResult: InPlaceMountResult? { libraryOps.lastMountApplePhotosResult }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let result = mountResult {
                        successCard(result)
                    } else {
                        permissionAndPreflightCard
                        if authState.canReadLibrary {
                            displayNameCard
                        }
                        guaranteesCard
                        if let mountError, !mountError.isEmpty {
                            AIWarningBanner(mountError)
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 16)
            }

            Divider()
            footerBar
        }
        .onAppear {
            refreshAuthAndPreflight()
        }
    }

    private var permissionAndPreflightCard: some View {
        AISurfaceCard(padded: false) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 12) {
                    Image(systemName: "photo.on.rectangle.angled")
                        .font(.system(size: 22))
                        .foregroundStyle(authState.canReadLibrary ? Color.accentColor : Color.orange)
                        .symbolRenderingMode(.hierarchical)
                        .frame(width: 28)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(TroveL10n.t("apple_photos.wizard.title", fallback: "接入本机 Apple 照片 / iCloud 照片"))
                            .font(.callout.weight(.semibold))
                        Text(authState.statusLabel)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Spacer(minLength: 8)

                    if authState == .notDetermined {
                        Button(TroveL10n.t("apple_photos.wizard.grant_btn", fallback: "请求「照片」权限…")) {
                            requestPermission()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(isMounting)
                    } else if authState == .denied || authState == .restricted {
                        Button(TroveL10n.t("apple_photos.wizard.open_settings", fallback: "打开系统设置…")) {
                            ApplePhotosBridge.shared.openPhotosPrivacySettings()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    } else {
                        Button {
                            refreshAuthAndPreflight()
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        .buttonStyle(.borderless)
                        .controlSize(.small)
                        .disabled(isLoadingPreflight || isMounting)
                        .help(TroveL10n.t("apple_photos.wizard.refresh_preflight", fallback: "重新读取照片库统计"))
                        .accessibilityLabel(TroveL10n.t("apple_photos.wizard.refresh_preflight", fallback: "重新读取照片库统计"))
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)

                if authState.canReadLibrary {
                    AISurfaceDivider()

                    if isLoadingPreflight {
                        HStack(spacing: 8) {
                            ProgressView()
                                .controlSize(.small)
                            Text(TroveL10n.t("apple_photos.wizard.probing", fallback: "正在读取本地照片元数据（零网络流量）…"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                    } else if let s = preflightSummary {
                        HStack(spacing: 16) {
                            metricPill(
                                label: TroveL10n.t("apple_photos.metric.total", fallback: "总计"),
                                value: "\(s.totalAssets)",
                                tint: .primary
                            )
                            metricPill(
                                label: TroveL10n.t("apple_photos.metric.local", fallback: "本机已有"),
                                value: "\(s.localCount)",
                                tint: .teal
                            )
                            metricPill(
                                label: TroveL10n.t("apple_photos.metric.cloud_only", fallback: "仅云端"),
                                value: "\(s.cloudOnlyCount)",
                                tint: s.cloudOnlyCount > 0 ? Color.accentColor : .secondary
                            )
                            metricPill(
                                label: TroveL10n.t("apple_photos.metric.albums", fallback: "相簿"),
                                value: "\(s.albumCount)",
                                tint: .secondary
                            )
                            if s.adjustedCount > 0 {
                                metricPill(
                                    label: TroveL10n.t("apple_photos.metric.edited", fallback: "已修图"),
                                    value: "\(s.adjustedCount)",
                                    tint: .secondary
                                )
                            }
                            Spacer()
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                    }
                }
            }
        }
    }

    private func metricPill(label: String, value: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value)
                .font(.callout.weight(.semibold).monospacedDigit())
                .foregroundStyle(tint)
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    private var displayNameCard: some View {
        AISurfaceCard(padded: false) {
            HStack(spacing: 12) {
                Text(TroveL10n.t("wizard.mount.display_name", fallback: "显示名称"))
                    .font(.callout.weight(.medium))
                    .frame(minWidth: 68, alignment: .leading)
                TextField(
                    TroveL10n.t("apple_photos.default_name", fallback: "Apple 照片"),
                    text: $displayName
                )
                .textFieldStyle(.roundedBorder)
                .disabled(isMounting)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
    }

    private var guaranteesCard: some View {
        AISurfaceCard(padded: false) {
            VStack(alignment: .leading, spacing: 8) {
                guaranteeRow(
                    symbol: "externaldrive.badge.checkmark",
                    tint: .teal,
                    title: TroveL10n.t("apple_photos.guarantee.zero_copy.title", fallback: "零拷贝、零重复下载"),
                    desc: TroveL10n.t("apple_photos.guarantee.zero_copy.desc", fallback: "经系统 PhotoKit 直接读取本机照片缓存与相簿结构，仅在库外 Application Support 建立轻量索引，不复制原片、不触发后台下载风暴。")
                )
                AISurfaceDivider()
                guaranteeRow(
                    symbol: "icloud.and.arrow.down",
                    tint: Color.accentColor,
                    title: TroveL10n.t("apple_photos.guarantee.cloud.title", fallback: "兼容「优化 Mac 储存空间」"),
                    desc: TroveL10n.t("apple_photos.guarantee.cloud.desc", fallback: "仅在 iCloud 云端的照片直接以本地预览图上墙并标记「仅云端」，仅在你手动点按下载原片或导出时才按需拉取。")
                )
                AISurfaceDivider()
                guaranteeRow(
                    symbol: "lock.shield",
                    tint: .secondary,
                    title: TroveL10n.t("apple_photos.guarantee.readonly.title", fallback: "严格只读保护 + 已编辑版本优先"),
                    desc: TroveL10n.t("apple_photos.guarantee.readonly.desc", fallback: "Trove 内的标签、评分、虚拟合集与隐藏均保存在独立索引中，绝不改动或删除系统「照片」原库；默认展示修图后版本，灯箱与导出支持随时切换原片。")
                )
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
        }
    }

    private func guaranteeRow(symbol: String, tint: Color, title: String, desc: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol)
                .font(.callout.weight(.semibold))
                .foregroundStyle(tint)
                .frame(width: 20)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.caption.weight(.semibold))
                Text(desc)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func successCard(_ result: InPlaceMountResult) -> some View {
        AISurfaceCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.title2)
                        .foregroundStyle(.teal)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(TroveL10n.t("apple_photos.wizard.done_title", fallback: "Apple 照片原位索引已就绪"))
                            .font(.callout.weight(.semibold))
                        Text(
                            String(
                                format: TroveL10n.t("apple_photos.wizard.done_stats", fallback: "已索引 %d 项照片/视频 · %d 个相簿（零原片复制）"),
                                result.itemCount,
                                result.folderCount
                            )
                        )
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private var footerBar: some View {
        HStack(spacing: 10) {
            if isMounting {
                ProgressView()
                    .controlSize(.small)
                Text(
                    photosSync.phaseLabel.isEmpty
                        ? TroveL10n.t("apple_photos.wizard.mounting", fallback: "正在建立 Apple 照片原位索引…")
                        : photosSync.phaseLabel
                )
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
            Spacer()

            if mountResult != nil {
                Button(TroveL10n.t("common.done", fallback: "开始浏览")) {
                    libraryOps.resetMountApplePhotosFeedbackIfIdle()
                    onDismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            } else {
                Button(
                    isMounting
                        ? TroveL10n.t("action.run_in_background", fallback: "后台继续")
                        : TroveL10n.t("common.cancel", fallback: "取消")
                ) {
                    onDismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button {
                    submitMount()
                } label: {
                    Label(
                        TroveL10n.t("apple_photos.wizard.mount_cta", fallback: "挂载 Apple 照片"),
                        systemImage: "photo.on.rectangle.angled"
                    )
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!authState.canReadLibrary || isMounting)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    private func requestPermission() {
        Task { @MainActor in
            let next = await ApplePhotosBridge.shared.requestReadOnlyAuthorization()
            authState = next
            appState.applePhotosAuthState = next
            if next.canReadLibrary {
                refreshAuthAndPreflight()
            }
        }
    }

    private func refreshAuthAndPreflight() {
        authState = ApplePhotosBridge.shared.currentAuthState()
        appState.applePhotosAuthState = authState
        guard authState.canReadLibrary else {
            preflightSummary = nil
            return
        }
        isLoadingPreflight = true
        Task.detached(priority: .userInitiated) {
            let summary = ApplePhotosBridge.shared.quickPreflightSummary()
            await MainActor.run {
                preflightSummary = summary
                isLoadingPreflight = false
            }
        }
    }

    private func submitMount() {
        libraryOps.startMountApplePhotos(displayName: displayName, appState: appState)
    }
}

// MARK: - Phase 2: Selective Album Import Sheet into Existing Managed `.trovelib`

/// Native macOS sheet allowing users with an open `.trovelib` managed library to selectively
/// import chosen Apple Photos albums (defaulting to local-only zero-download mode + automatic dedup).
struct ApplePhotosImportSheet: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var libraryOps: LibraryOperationsController
    @Environment(\.dismiss) private var dismiss

    init(appState: AppState) {
        self.appState = appState
        self._libraryOps = ObservedObject(wrappedValue: appState.libraryOps)
    }

    @ViewState private var authState: ApplePhotosAuthState = ApplePhotosBridge.shared.currentAuthState()
    @ViewState private var albums: [ApplePhotosAlbumSummary] = []
    @ViewState private var selectedAlbumLocalIds: Set<String> = []
    @ViewState private var searchQuery: String = ""
    @ViewState private var targetFolderId: String = ""
    @ViewState private var versionMode: ApplePhotosVersionMode = .edited
    @ViewState private var allowCloudDownload: Bool = false
    @ViewState private var allowReimportDuplicates: Bool = false
    @ViewState private var importedLedgerCount: Int = 0
    @ViewState private var isLoadingAlbums: Bool = false
    @ViewState private var showClearLedgerConfirm: Bool = false

    private var isImporting: Bool { libraryOps.isImportingApplePhotos }
    private var progressDone: Int { libraryOps.applePhotosImportDone }
    private var progressTotal: Int { libraryOps.applePhotosImportTotal }
    private var currentItemName: String { libraryOps.applePhotosImportCurrentName }
    private var lastResult: AppState.ApplePhotosSelectiveImportResult? { libraryOps.lastApplePhotosImportResult }

    private var filteredAlbums: [ApplePhotosAlbumSummary] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return albums }
        return albums.filter { $0.title.lowercased().contains(q) }
    }

    private var canStartImport: Bool {
        authState.canReadLibrary
            && !selectedAlbumLocalIds.isEmpty
            && !isImporting
            && appState.libraryKind == .troveManaged
            && !appState.isApplePhotosLibrary
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()

            if !authState.canReadLibrary {
                permissionPlaceholder
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        albumPickerCard
                        optionsCard
                        if let res = lastResult {
                            resultCard(res)
                        }
                    }
                    .padding(20)
                }
            }

            Divider()
            footerBar
        }
        .frame(width: 600, height: 580)
        .onAppear {
            loadAlbumsIfAuthorized()
            importedLedgerCount = appState.applePhotosImportedLedgerCount()
        }
        .troveOnChange(of: isImporting) { _, importing in
            if !importing {
                importedLedgerCount = appState.applePhotosImportedLedgerCount()
            }
        }
        .alert(
            TroveL10n.t("apple_photos.import.clear_ledger_confirm_title", fallback: "清除已导入去重记录？"),
            isPresented: $showClearLedgerConfirm
        ) {
            Button(TroveL10n.t("common.cancel", fallback: "取消"), role: .cancel) {}
            Button(TroveL10n.t("apple_photos.import.clear_ledger_confirm_cta", fallback: "清除记录"), role: .destructive) {
                if appState.resetApplePhotosImportLedger() {
                    importedLedgerCount = appState.applePhotosImportedLedgerCount()
                }
            }
        } message: {
            Text(TroveL10n.f(
                "apple_photos.import.clear_ledger_confirm_msg",
                fallback: "将清除 %d 条历史导入去重记录，不会删除库中已有素材；后续重新导入相同相簿时将不再自动跳过此前已导入的照片。",
                importedLedgerCount
            ))
        }
    }

    private var headerBar: some View {
        HStack(spacing: 12) {
            Image(systemName: "square.and.arrow.down.on.square")
                .font(.title2)
                .foregroundStyle(Color.accentColor)
                .symbolRenderingMode(.hierarchical)
            VStack(alignment: .leading, spacing: 2) {
                Text(TroveL10n.t("apple_photos.import.title", fallback: "从 Apple 照片导入相簿到当前库"))
                    .font(.headline)
                Text(
                    String(
                        format: TroveL10n.t("apple_photos.import.subtitle", fallback: "目标原生库：%@ · 自动跳过已导入重复项"),
                        appState.libraryName
                    )
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    private var permissionPlaceholder: some View {
        VStack(spacing: 12) {
            Spacer()
            Image(systemName: "photo.on.rectangle.angled")
                .font(.system(size: 36))
                .foregroundStyle(.secondary)
            Text(authState.statusLabel)
                .font(.headline)
            Text(TroveL10n.t("apple_photos.import.perm_desc", fallback: "授权只读访问后，可挑选特定相簿将本机已下载的照片增量导入当前 .trovelib 资源库。"))
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 380)
            if authState == .notDetermined {
                Button(TroveL10n.t("apple_photos.wizard.grant_btn", fallback: "请求「照片」权限…")) {
                    Task { @MainActor in
                        authState = await ApplePhotosBridge.shared.requestReadOnlyAuthorization()
                        loadAlbumsIfAuthorized()
                    }
                }
                .buttonStyle(.borderedProminent)
            } else {
                Button(TroveL10n.t("apple_photos.wizard.open_settings", fallback: "打开系统设置…")) {
                    ApplePhotosBridge.shared.openPhotosPrivacySettings()
                }
                .buttonStyle(.bordered)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }

    private var albumPickerCard: some View {
        AISurfaceCard(padded: false) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 8) {
                    AISectionHeader(TroveL10n.t("apple_photos.import.select_albums", fallback: "选择要导入的相簿"))
                    Spacer()
                    TextField(
                        TroveL10n.t("apple_photos.import.search_albums", fallback: "筛选相簿…"),
                        text: $searchQuery
                    )
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .frame(width: 170)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)

                AISurfaceDivider()

                if isLoadingAlbums {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(TroveL10n.t("apple_photos.import.loading_albums", fallback: "正在读取相簿列表…"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(14)
                } else if filteredAlbums.isEmpty {
                    Text(TroveL10n.t("apple_photos.import.no_albums", fallback: "未找到可选相簿"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(14)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(filteredAlbums) { album in
                                let isSelected = selectedAlbumLocalIds.contains(album.localIdentifier)
                                Button {
                                    if isSelected {
                                        selectedAlbumLocalIds.remove(album.localIdentifier)
                                    } else {
                                        selectedAlbumLocalIds.insert(album.localIdentifier)
                                    }
                                } label: {
                                    HStack(spacing: 10) {
                                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                            .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                                        Image(systemName: album.sfSymbol)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .frame(width: 16)
                                        Text(album.title)
                                            .font(.callout)
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                        Spacer()
                                        Text("\(album.assetCount)")
                                            .font(.caption.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 8)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .disabled(isImporting)
                            }
                        }
                    }
                    .frame(height: 200)
                }
            }
        }
    }

    private var optionsCard: some View {
        AISurfaceCard(padded: false) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 12) {
                    Text(TroveL10n.t("apple_photos.import.target_folder", fallback: "目标文件夹"))
                        .font(.callout.weight(.medium))
                        .frame(minWidth: 90, alignment: .leading)
                    Picker(
                        TroveL10n.t("apple_photos.import.target_folder", fallback: "目标文件夹"),
                        selection: $targetFolderId
                    ) {
                        Text(TroveL10n.t("apple_photos.import.root_unfiled", fallback: "未分类（根目录）")).tag("")
                        ForEach(appState.flatFolders.filter { !$0.isPhysicalFS }, id: \.id) { f in
                            Text(String(repeating: "  ", count: f.depth) + f.name).tag(f.id)
                        }
                    }
                    .labelsHidden()
                    .disabled(isImporting)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)

                AISurfaceDivider()

                HStack(spacing: 12) {
                    Text(TroveL10n.t("apple_photos.export.version_title", fallback: "导入版本"))
                        .font(.callout.weight(.medium))
                        .frame(minWidth: 90, alignment: .leading)
                    Picker(
                        TroveL10n.t("apple_photos.export.version_title", fallback: "导入版本"),
                        selection: $versionMode
                    ) {
                        ForEach(ApplePhotosVersionMode.allCases) { ver in
                            Text(ver.shortLabel).tag(ver)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 170)
                    .disabled(isImporting)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)

                AISurfaceDivider()

                VStack(alignment: .leading, spacing: 4) {
                    Toggle(
                        TroveL10n.t("apple_photos.import.allow_cloud", fallback: "允许按需从 iCloud 下载尚未缓存到本机的原片"),
                        isOn: $allowCloudDownload
                    )
                    .disabled(isImporting)
                    Text(
                        allowCloudDownload
                            ? TroveL10n.t("apple_photos.import.allow_cloud_on", fallback: "开启后会从 iCloud 拉取选中相簿中的云端原片，可能产生流量与磁盘占用。")
                            : TroveL10n.t("apple_photos.import.allow_cloud_off", fallback: "默认关闭：仅导入本机已下载原片，严格跳过仅云端项，绝不触发重复下载。")
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)

                AISurfaceDivider()

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Toggle(
                            TroveL10n.t("apple_photos.import.allow_reimport", fallback: "允许重新导入已导入照片"),
                            isOn: $allowReimportDuplicates
                        )
                        .disabled(isImporting)

                        Spacer(minLength: 8)

                        if importedLedgerCount > 0 {
                            Button(TroveL10n.f("apple_photos.import.clear_ledger_btn", fallback: "清除去重记录 (%d)", importedLedgerCount)) {
                                showClearLedgerConfirm = true
                            }
                            .buttonStyle(.borderless)
                            .controlSize(.small)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .disabled(isImporting)
                            .help(TroveL10n.t("apple_photos.import.clear_ledger_help", fallback: "清除当前库的 Apple 照片去重记录，后续导入将不再跳过历史已导入项"))
                        }
                    }
                    Text(
                        allowReimportDuplicates
                            ? TroveL10n.t("apple_photos.import.allow_reimport_on", fallback: "开启后将忽略历史去重记录，重新导入所选相簿中此前已导入过的照片。")
                            : TroveL10n.t("apple_photos.import.allow_reimport_off", fallback: "默认关闭：自动跳过此前已导入当前库的重复照片，避免重复入库。")
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
        }
    }

    private func resultCard(_ res: AppState.ApplePhotosSelectiveImportResult) -> some View {
        AISurfaceCard {
            HStack(spacing: 10) {
                Image(systemName: res.importedCount > 0 ? "checkmark.circle.fill" : "info.circle.fill")
                    .font(.title3)
                    .foregroundStyle(res.importedCount > 0 ? .teal : .secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(
                        String(
                            format: TroveL10n.t("apple_photos.import.summary", fallback: "已导入 %d 项 · 跳过仅云端 %d 项 · 跳过已导入 %d 项"),
                            res.importedCount,
                            res.skippedCloudCount,
                            res.skippedDuplicateCount
                        )
                    )
                    .font(.callout.weight(.medium).monospacedDigit())
                    if res.failedCount > 0 {
                        Text(String(format: TroveL10n.t("apple_photos.import.failed_count", fallback: "失败 %d 项"), res.failedCount))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.orange)
                    }
                }
                Spacer()
            }
        }
    }

    private var footerBar: some View {
        HStack(spacing: 10) {
            if isImporting {
                ProgressView()
                    .controlSize(.small)
                Text(
                    String(
                        format: TroveL10n.t("apple_photos.import.progress", fallback: "正在导入 %d / %d · %@"),
                        progressDone,
                        max(1, progressTotal),
                        currentItemName
                    )
                )
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            }
            Spacer()

            if isImporting {
                Button(TroveL10n.t("apple_photos.import.cancel_btn", fallback: "取消导入")) {
                    libraryOps.cancelApplePhotosSelectiveImport()
                }
                .buttonStyle(.bordered)

                Button(TroveL10n.t("action.run_in_background", fallback: "后台继续")) {
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.cancelAction)
            } else {
                Button(TroveL10n.t("common.close", fallback: "关闭")) {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button {
                    startImport()
                } label: {
                    Label(
                        TroveL10n.t("apple_photos.import.cta", fallback: "开始导入所选相簿"),
                        systemImage: "square.and.arrow.down"
                    )
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!canStartImport)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    private func loadAlbumsIfAuthorized() {
        authState = ApplePhotosBridge.shared.currentAuthState()
        guard authState.canReadLibrary else { return }
        isLoadingAlbums = true
        Task.detached(priority: .userInitiated) {
            let list = ApplePhotosBridge.shared.listSelectableAlbums()
            await MainActor.run {
                albums = list
                isLoadingAlbums = false
            }
        }
    }

    private func startImport() {
        let chosen = Array(selectedAlbumLocalIds)
        let folderTarget = targetFolderId.isEmpty ? nil : targetFolderId
        libraryOps.startApplePhotosSelectiveImport(
            albumLocalIds: chosen,
            targetFolderId: folderTarget,
            version: versionMode,
            allowCloudDownload: allowCloudDownload,
            allowReimportDuplicates: allowReimportDuplicates,
            appState: appState
        )
    }
}
