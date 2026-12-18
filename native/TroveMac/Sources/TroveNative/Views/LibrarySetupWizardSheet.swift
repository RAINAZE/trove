import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Shared Library Kind Capsule Badge

struct LibraryKindBadge: View {
    let kind: LibraryKind
    var isApplePhotos: Bool = false
    var compact: Bool = false

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    private var tintColor: Color {
        if isApplePhotos { return .pink }
        switch kind {
        case .troveManaged: return .accentColor
        case .inPlaceFolder: return .teal
        case .eagleLegacy: return .orange
        }
    }

    private var baseNSColor: NSColor {
        if isApplePhotos { return .systemPink }
        switch kind {
        case .troveManaged: return .controlAccentColor
        case .inPlaceFolder: return .systemTeal
        case .eagleLegacy: return .systemOrange
        }
    }

    private var foregroundTint: Color {
        let base = baseNSColor.usingColorSpace(.sRGB) ?? baseNSColor
        if colorScheme == .dark {
            let fraction: CGFloat = (contrast == .increased) ? 0.62 : 0.48
            return Color(nsColor: base.blended(withFraction: fraction, of: .white) ?? base)
        }
        if contrast == .increased {
            return Color(nsColor: base.blended(withFraction: 0.18, of: .black) ?? base)
        }
        return tintColor
    }

    private var symbolName: String {
        isApplePhotos ? "photo.on.rectangle.angled" : kind.sfSymbol
    }

    private var badgeLabel: String {
        isApplePhotos
            ? TroveL10n.t("libmgr.badge.apple_photos", fallback: "Apple 照片")
            : kind.badgeLabel
    }

    var body: some View {
        HStack(spacing: compact ? 3 : 4) {
            if !compact {
                Image(systemName: symbolName)
                    .font(.system(size: 9.5, weight: .semibold))
            }
            Text(badgeLabel)
                .font((compact ? Font.system(size: 10, weight: .semibold) : Font.caption2.weight(.semibold)))
                .lineLimit(1)
        }
        .foregroundStyle(foregroundTint)
        .padding(.horizontal, compact ? 5.5 : 7)
        .padding(.vertical, compact ? 1.5 : 2.5)
        .background(tintColor.opacity(colorScheme == .dark ? 0.22 : 0.12), in: Capsule())
        .overlay(
            Capsule()
                .strokeBorder(
                    (colorScheme == .dark ? foregroundTint : tintColor)
                        .opacity(contrast == .increased ? 0.55 : (colorScheme == .dark ? 0.38 : 0.28)),
                    lineWidth: 0.5
                )
        )
        .fixedSize()
    }
}

/// Restrained, low-saturation macOS segmented control for modal wizard sheets so only the primary CTA carries saturated accent blue.
private struct WizardSegmentedControl<Option: Hashable>: View {
    struct Segment: Identifiable {
        let value: Option
        let label: String
        var id: Option { value }
    }

    let segments: [Segment]
    @Binding var selection: Option
    var equalWidth: Bool = true
    var animationsEnabled: Bool = true
    var accessibilityLabelText: String = ""

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ViewState private var hoveredValue: Option? = nil

    var body: some View {
        let trackShape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        let pillShape = RoundedRectangle(cornerRadius: 6, style: .continuous)

        HStack(spacing: 2) {
            ForEach(segments) { seg in
                let isSelected = (selection == seg.value)
                let isHovered = (hoveredValue == seg.value)
                Button {
                    if selection != seg.value {
                        selection = seg.value
                    }
                } label: {
                    Text(seg.label)
                        .font(.callout.weight(isSelected ? .semibold : .regular))
                        .foregroundStyle(isSelected ? Color.primary : Color.secondary)
                        .lineLimit(1)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 4)
                        .frame(maxWidth: equalWidth ? .infinity : nil, minHeight: 24)
                        .background {
                            if isSelected {
                                pillShape
                                    .fill(
                                        colorScheme == .dark
                                            ? Color.primary.opacity(0.15)
                                            : Color(nsColor: .controlBackgroundColor)
                                    )
                                    .overlay(
                                        pillShape
                                            .strokeBorder(
                                                Color.primary.opacity(
                                                    contrast == .increased
                                                        ? 0.28
                                                        : (colorScheme == .dark ? 0.14 : 0.08)
                                                ),
                                                lineWidth: 0.5
                                            )
                                    )
                                    .shadow(
                                        color: Color(nsColor: .shadowColor).opacity(colorScheme == .dark ? 0.16 : 0.08),
                                        radius: 1.5,
                                        x: 0,
                                        y: 0.5
                                    )
                            } else if isHovered {
                                pillShape
                                    .fill(Color.primary.opacity(0.045))
                            }
                        }
                        .contentShape(pillShape)
                }
                .buttonStyle(.plain)
                .onHover { hovering in
                    hoveredValue = hovering ? seg.value : (hoveredValue == seg.value ? nil : hoveredValue)
                }
                .accessibilityAddTraits(isSelected ? [.isSelected] : [])
            }
        }
        .padding(2.5)
        .background(
            Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.055),
            in: trackShape
        )
        .overlay(
            trackShape
                .strokeBorder(
                    Color.primary.opacity(contrast == .increased ? 0.22 : 0.08),
                    lineWidth: 0.5
                )
                .allowsHitTesting(false)
        )
        .troveAnimation(
            .easeOut(duration: 0.14),
            value: selection,
            enabled: animationsEnabled,
            reduceMotion: reduceMotion
        )
        .accessibilityElement(children: .contain)
        .accessibilityLabel(accessibilityLabelText)
    }
}

// MARK: - Library Setup & Migration Wizard Sheet (620x480 Liquid Glass)

struct LibrarySetupWizardSheet: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var libraryOps: LibraryOperationsController
    let initialMode: LibrarySetupWizardMode
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(appState: AppState, initialMode: LibrarySetupWizardMode) {
        self.appState = appState
        self._libraryOps = ObservedObject(wrappedValue: appState.libraryOps)
        self.initialMode = initialMode
    }

    enum WizardTab: String, CaseIterable, Identifiable, Hashable {
        case create
        case migrate
        case mountInPlace
        case mountApplePhotos

        var id: String { rawValue }

        var label: String {
            switch self {
            case .create: return TroveL10n.t("wizard.tab.create", fallback: "新建资源库")
            case .migrate: return TroveL10n.t("wizard.tab.migrate", fallback: "从 Eagle 迁移")
            case .mountInPlace: return TroveL10n.t("wizard.tab.mount", fallback: "挂载文件夹")
            case .mountApplePhotos: return TroveL10n.t("wizard.tab.apple_photos", fallback: "Apple 照片")
            }
        }
    }

    private enum MigrateStep: Int, CaseIterable {
        case selectSource = 1
        case configureDestination = 2
        case progressAndSummary = 3

        var shortTitle: String {
            switch self {
            case .selectSource: return TroveL10n.t("wizard.migrate.step1", fallback: "1. 选择源库")
            case .configureDestination: return TroveL10n.t("wizard.migrate.step2", fallback: "2. 位置与模式")
            case .progressAndSummary: return TroveL10n.t("wizard.migrate.step3", fallback: "3. 执行迁移")
            }
        }
    }

    private struct EaglePreflightInfo: Equatable {
        let sourcePath: String
        let name: String
        let itemCount: Int
        let folderCount: Int
        let tagCount: Int
        let smartFolderCount: Int
        let caches: TrovePaths.DerivedCacheAvailability
    }

    private struct VolumeCloneProbe: Equatable {
        let sameVolume: Bool
        let supportsCloning: Bool
        let sourceVolumeName: String?
        let destinationVolumeName: String?

        var canCloneSameVolume: Bool { sameVolume && supportsCloning }
    }

    // Shared wizard state
    @ViewState private var activeTab: WizardTab = .create
    @ViewState private var didInitialize: Bool = false

    // Tab 1: Create managed .trovelib state
    @ViewState private var createName: String = TroveL10n.t("wizard.create.default_name", fallback: "我的素材库")
    @ViewState private var lastSuggestedCreateName: String = TroveL10n.t("wizard.create.default_name", fallback: "我的素材库")
    @ViewState private var createNameUserEdited: Bool = false
    @ViewState private var createParentDir: URL = LibrarySetupWizardSheet.defaultPicturesDirectory()
    @ViewState private var importAfterCreate: Bool = false
    @ViewState private var initialImportURLs: [URL] = []

    // Tab 2: Eagle migration state
    @ViewState private var migrateStep: MigrateStep = .selectSource
    @ViewState private var migrateSourcePath: String = ""
    @ViewState private var sourceRecognized = false
    @ViewState private var preflightInfo: EaglePreflightInfo? = nil
    @ViewState private var preflightError: String? = nil
    @ViewState private var preflightTask: Task<Void, Never>? = nil

    @ViewState private var migrateDestName: String = ""
    @ViewState private var migrateDestParentDir: URL = LibrarySetupWizardSheet.defaultPicturesDirectory()
    @ViewState private var volumeProbe: VolumeCloneProbe = VolumeCloneProbe(
        sameVolume: false,
        supportsCloning: false,
        sourceVolumeName: nil,
        destinationVolumeName: nil
    )
    @ViewState private var selectedFileMode: MigrationFileCopyMode = .clonefile
    @ViewState private var userOverrodeFileMode: Bool = false
    @ViewState private var migrateAICache: Bool = true
    @ViewState private var verifySHA256: Bool = false
    @ViewState private var showAdvancedMigrateOptions: Bool = false
    @ViewState private var migrationStartedAt: Date? = nil
    @ViewState private var migrationElapsedSeconds: Double? = nil

    // Tab 3: Mount In-Place folder state
    @ViewState private var mountSelectedPath: String = ""
    @ViewState private var mountDisplayName: String = ""
    @ViewState private var mountValidation: InPlaceMountPathValidation? = nil
    @ViewState private var mountVolumeProbe: NetworkVolumeProbeInfo? = nil
    @ViewState private var mountNetProfile: NetworkVolumeProfileMode = .auto
    @ViewState private var mountExtraIgnoresDraft: String = ""

    private var isCreating: Bool { libraryOps.isCreatingLibrary }
    private var createError: String? { libraryOps.createLibraryError }

    private var migrateSnapshot: MigrationPollSnapshot? { libraryOps.eagleMigrateSnapshot }
    private var migrateStartError: String? { libraryOps.eagleMigrateStartError }
    private var isCancellingMigration: Bool { libraryOps.isCancellingEagleMigration }
    private var finalMigratedPath: String { libraryOps.eagleFinalMigratedPath }

    private var isMountingInPlace: Bool { libraryOps.isMountingInPlace }
    private var mountError: String? { libraryOps.mountInPlaceError }
    private var mountSuccessResult: InPlaceMountResult? { libraryOps.lastMountInPlaceResult }

    private var isMigrationRunning: Bool {
        libraryOps.isMigratingEagle
    }

    private var isWizardBusy: Bool {
        isMigrationRunning || isCreating || isMountingInPlace || libraryOps.isMountingApplePhotos
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()

            Group {
                switch activeTab {
                case .create:
                    createTabContent
                case .migrate:
                    migrateTabContent
                case .mountInPlace:
                    mountInPlaceTabContent
                case .mountApplePhotos:
                    ApplePhotosMountWizardView(appState: appState, onDismiss: { dismiss() })
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .troveAnimation(
                .easeOut(duration: 0.15),
                value: activeTab,
                enabled: appState.displayOptions.enableAnimations,
                reduceMotion: reduceMotion
            )
        }
        .frame(width: 620, height: 480)
        .troveOnChange(of: activeTab) { _, nextTab in
            if nextTab == .migrate && libraryOps.hasActiveOrFinishedEagleMigration {
                migrateStep = .progressAndSummary
            }
            if nextTab == .mountInPlace && !mountSelectedPath.isEmpty {
                mountValidation = AppState.validateInPlaceMountPath(mountSelectedPath)
                mountVolumeProbe = NetworkVolumeBookmarkStore.probeVolume(
                    at: URL(fileURLWithPath: mountSelectedPath, isDirectory: true)
                )
            }
        }
        .troveOnChange(of: createParentDir) { _, nextDir in
            refreshSuggestedCreateName(for: nextDir)
        }
        .onAppear {
            initializeIfNeeded()
        }
        .onDisappear {
            // Only cancel lightweight source preflight probe; all long-running jobs
            // (creation, Eagle migration, In-Place mount, Apple Photos mount) live in
            // `appState.libraryOps` and continue cleanly in the background.
            preflightTask?.cancel()
            preflightTask = nil
        }
    }

    // MARK: - Header Bar

    private var headerBar: some View {
        VStack(spacing: 10) {
            HStack {
                Text(TroveL10n.t("wizard.header.title", fallback: "资源库向导"))
                    .font(.headline)
                Spacer()
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 16))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(TroveL10n.t("wizard.header.close_a11y", fallback: "关闭资源库向导"))
                .help(isWizardBusy ? TroveL10n.t("wizard.header.close_bg_help", fallback: "关闭向导（任务将在后台继续运行）") : TroveL10n.t("wizard.header.close_help", fallback: "关闭向导"))
            }

            WizardSegmentedControl(
                segments: WizardTab.allCases.map { .init(value: $0, label: $0.label) },
                selection: $activeTab,
                equalWidth: true,
                animationsEnabled: appState.displayOptions.enableAnimations,
                accessibilityLabelText: TroveL10n.t("wizard.header.mode_a11y", fallback: "切换新建资源库、从 Eagle 迁移或挂载文件夹模式")
            )
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    // MARK: - Initialization

    private func initializeIfNeeded() {
        guard !didInitialize else { return }
        didInitialize = true

        createParentDir = Self.defaultPicturesDirectory()
        createNameUserEdited = false
        refreshSuggestedCreateName(for: createParentDir)

        switch initialMode {
        case .create:
            activeTab = .create
            let queuedImportURLs = appState.sheetRouter.wizardInitialImportURLs
            if !queuedImportURLs.isEmpty {
                appState.sheetRouter.wizardInitialImportURLs = []
                initialImportURLs = queuedImportURLs
                importAfterCreate = true
            }
            prefillDefaultEagleSourceIfAvailable(explicitPath: nil)
        case .migrate(let preselectedSource):
            activeTab = .migrate
            if libraryOps.hasActiveOrFinishedEagleMigration {
                if !libraryOps.eagleMigrateSourcePath.isEmpty {
                    migrateSourcePath = libraryOps.eagleMigrateSourcePath
                }
                selectedFileMode = libraryOps.eagleMigrateFileMode
                migrateStep = .progressAndSummary
            } else {
                prefillDefaultEagleSourceIfAvailable(explicitPath: preselectedSource)
            }
        case .mountInPlace:
            activeTab = .mountInPlace
            let queuedMountURL = appState.sheetRouter.wizardInitialMountURL
            appState.sheetRouter.wizardInitialMountURL = nil
            if let pendingPath = queuedMountURL?.path ?? WorkspaceWindowManager.shared.consumePendingInPlaceMountPath(),
               !pendingPath.isEmpty
            {
                mountSelectedPath = pendingPath
                mountValidation = AppState.validateInPlaceMountPath(pendingPath)
                mountVolumeProbe = NetworkVolumeBookmarkStore.probeVolume(
                    at: URL(fileURLWithPath: pendingPath, isDirectory: true)
                )
                let folderName = URL(fileURLWithPath: pendingPath).lastPathComponent
                mountDisplayName = folderName.isEmpty ? pendingPath : folderName
            } else if !libraryOps.mountingInPlacePath.isEmpty {
                mountSelectedPath = libraryOps.mountingInPlacePath
                mountValidation = AppState.validateInPlaceMountPath(libraryOps.mountingInPlacePath)
                mountVolumeProbe = NetworkVolumeBookmarkStore.probeVolume(
                    at: URL(fileURLWithPath: libraryOps.mountingInPlacePath, isDirectory: true)
                )
                mountDisplayName = libraryOps.mountingInPlaceName
            }
            prefillDefaultEagleSourceIfAvailable(explicitPath: nil)
        case .mountApplePhotos:
            activeTab = .mountApplePhotos
            prefillDefaultEagleSourceIfAvailable(explicitPath: nil)
        }
    }

    private func prefillDefaultEagleSourceIfAvailable(explicitPath: String?) {
        let candidate: String? = {
            if let p = explicitPath, !p.isEmpty, AppState.detectLibraryKind(p) == .eagleLegacy {
                return p
            }
            if appState.libHandle != nil,
               appState.libraryKind == .eagleLegacy,
               !appState.libraryPath.isEmpty
            {
                return appState.libraryPath
            }
            return appState.recentLibraries.first(where: { $0.resolvedKind == .eagleLegacy })?.path
        }()

        if let candidate {
            selectEagleSource(path: candidate)
        }
    }

    // MARK: - Tab 1: Create Managed .trovelib

    private var cleanCreateName: String {
        Self.normalizeLibraryStem(createName, strippingExtension: "trovelib")
    }

    private var createTargetURL: URL {
        let stem = cleanCreateName.isEmpty ? "Trove" : cleanCreateName
        return createParentDir.appendingPathComponent("\(stem).trovelib", isDirectory: true)
    }

    private func refreshSuggestedCreateName(for parentDir: URL) {
        let defaultName = TroveL10n.t("wizard.create.default_name", fallback: "我的素材库")
        let base = createNameUserEdited
            ? (cleanCreateName.isEmpty ? defaultName : cleanCreateName)
            : defaultName
        let suggested = Self.suggestNonConflictingName(base: base, in: parentDir, ext: "trovelib")
        lastSuggestedCreateName = suggested
        if createName != suggested {
            createName = suggested
        }
    }

    private var createValidationError: String? {
        let trimmed = createName.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return TroveL10n.t("wizard.err.empty_name", fallback: "请输入资源库名称")
        }
        if Self.containsIllegalFilenameChars(trimmed) {
            return TroveL10n.t("wizard.err.illegal_chars", fallback: "资源库名称不能包含斜杠（/）、冒号（:）或控制字符")
        }
        if cleanCreateName.hasPrefix(".") {
            return TroveL10n.t("wizard.err.leading_dot", fallback: "资源库名称不能以点号（.）开头")
        }
        let fm = FileManager.default
        var isDir: ObjCBool = false
        let parentExists = fm.fileExists(atPath: createParentDir.path, isDirectory: &isDir)
        if parentExists {
            if !isDir.boolValue {
                return TroveL10n.t("wizard.err.not_folder", fallback: "所选存放路径不是文件夹，请重新选择存放位置")
            }
        } else if !appState.cloudProvider.canAutoCreateCloudParentDirectory(createParentDir) {
            return TroveL10n.t("wizard.err.parent_missing", fallback: "所选父目录不存在，请重新选择存放位置")
        }
        if fm.fileExists(atPath: createTargetURL.path) {
            return TroveL10n.f("wizard.err.exists", fallback: "目标位置已存在同名资源库「%@」，请更换名称或目录", createTargetURL.lastPathComponent)
        }
        return nil
    }

    private var createTabContent: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    AISectionHeader(
                        TroveL10n.t("wizard.create.header", fallback: "新建带版本保护的素材库"),
                        subtitle: TroveL10n.t("wizard.create.subtitle", fallback: "单包收纳 · 版本历史 · 完整撤销")
                    ) {
                        AIStatusBadge(TroveL10n.t("day0.card.create.badge", fallback: "推荐"), style: .accent)
                    }

                    AISurfaceCard(padded: false) {
                        VStack(alignment: .leading, spacing: 0) {
                            HStack(spacing: 12) {
                                Text(TroveL10n.t("wizard.create.name_label", fallback: "资源库名称"))
                                    .font(.callout.weight(.medium))
                                    .frame(minWidth: 84, alignment: .leading)
                                TextField(TroveL10n.t("wizard.create.name_placeholder", fallback: "例如：我的设计素材库"), text: $createName)
                                    .textFieldStyle(.roundedBorder)
                                    .troveOnChange(of: createName) { _, nextValue in
                                        if nextValue != lastSuggestedCreateName {
                                            createNameUserEdited = true
                                        }
                                        libraryOps.resetCreateLibraryFeedbackIfIdle()
                                    }
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 11)

                            AISurfaceDivider()

                            if let icloudDefaultDir = appState.cloudProvider.defaultTroveCloudFolderURL {
                                let isTargetingICloud = appState.cloudProvider.isUbiquitousPath(createParentDir)
                                HStack(spacing: 12) {
                                    Text(TroveL10n.t("wizard.create.storage_label", fallback: "存储位置"))
                                        .font(.callout.weight(.medium))
                                        .frame(minWidth: 84, alignment: .leading)
                                    WizardSegmentedControl(
                                        segments: [
                                            .init(value: false, label: TroveL10n.t("wizard.create.storage_local", fallback: "本地磁盘")),
                                            .init(value: true, label: TroveL10n.t("wizard.create.storage_icloud", fallback: "iCloud Drive · 自动安全模式")),
                                        ],
                                        selection: Binding(
                                            get: { isTargetingICloud },
                                            set: { wantCloud in
                                                if wantCloud {
                                                    createParentDir = icloudDefaultDir
                                                } else {
                                                    createParentDir = Self.defaultPicturesDirectory()
                                                }
                                                libraryOps.resetCreateLibraryFeedbackIfIdle()
                                            }
                                        ),
                                        equalWidth: false,
                                        animationsEnabled: appState.displayOptions.enableAnimations,
                                        accessibilityLabelText: TroveL10n.t("wizard.create.storage_picker", fallback: "快速选择存储位置")
                                    )
                                    Spacer(minLength: 0)
                                }
                                .padding(.horizontal, 14)
                                .padding(.vertical, 9)

                                AISurfaceDivider()
                            }

                            HStack(spacing: 12) {
                                Text(TroveL10n.t("wizard.field.location", fallback: "存放位置"))
                                    .font(.callout.weight(.medium))
                                    .frame(minWidth: 84, alignment: .leading)
                                Text(Self.abbreviatedPath(createParentDir.path))
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer(minLength: 6)
                                Button(TroveL10n.t("wizard.btn.choose_location", fallback: "选择位置…")) {
                                    if let chosen = Self.chooseDirectoryPanel(
                                        message: TroveL10n.t("wizard.create.panel_msg", fallback: "选择新建 .trovelib 资源库的存放目录"),
                                        initialDir: createParentDir
                                    ) {
                                        createParentDir = chosen
                                        libraryOps.resetCreateLibraryFeedbackIfIdle()
                                    }
                                }
                                .controlSize(.small)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)

                            if appState.cloudProvider.isUbiquitousPath(createParentDir) {
                                AISurfaceDivider()
                                HStack(spacing: 7) {
                                    Image(systemName: "icloud.and.arrow.up")
                                        .font(.caption)
                                        .foregroundStyle(Color.accentColor)
                                    Text(TroveL10n.t("wizard.create.icloud_note", fallback: "已检测到 iCloud Drive 目录：将自动开启云同步安全模式与多设备写入保护。"))
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                .padding(.horizontal, 14)
                                .padding(.vertical, 8)
                            }

                            AISurfaceDivider()

                            HStack(alignment: .top, spacing: 12) {
                                Text(TroveL10n.t("wizard.create.full_path", fallback: "完整路径"))
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.secondary)
                                    .frame(minWidth: 84, alignment: .leading)
                                HStack(spacing: 6) {
                                    Image(systemName: "shippingbox.fill")
                                        .font(.caption)
                                        .foregroundStyle(Color.accentColor)
                                    Text(createTargetURL.path)
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                        .truncationMode(.middle)
                                        .textSelection(.enabled)
                                }
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                        }
                    }

                    if let validationMsg = createValidationError {
                        AIWarningBanner(validationMsg)
                    } else if let createError, !createError.isEmpty {
                        AIWarningBanner(createError)
                    }

                    AISurfaceCard {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(alignment: .center, spacing: 12) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(TroveL10n.t("wizard.create.import_after", fallback: "创建后立刻导入文件夹或素材"))
                                        .font(.callout.weight(.medium))
                                    Text(TroveL10n.t("wizard.create.import_after_desc", fallback: "保留原有子文件夹层级，同盘导入无需额外占盘"))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 8)
                                Toggle("", isOn: $importAfterCreate)
                                    .labelsHidden()
                                    .toggleStyle(.switch)
                                    .controlSize(.small)
                                    .accessibilityLabel(TroveL10n.t("wizard.create.import_after", fallback: "创建后立刻导入文件夹或素材"))
                            }

                            if importAfterCreate {
                                HStack(spacing: 8) {
                                    Image(systemName: initialImportURLs.isEmpty ? "folder.badge.plus" : "checkmark.circle.fill")
                                        .font(.caption)
                                        .foregroundStyle(initialImportURLs.isEmpty ? Color.secondary : Color.green)
                                    Text(initialImportSummaryText)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    Spacer(minLength: 6)
                                    if !initialImportURLs.isEmpty {
                                        Button(TroveL10n.t("action.clear", fallback: "清空"), role: .destructive) {
                                            initialImportURLs.removeAll()
                                        }
                                        .buttonStyle(.borderless)
                                        .font(.caption)
                                    }
                                    Button(
                                        initialImportURLs.isEmpty
                                            ? TroveL10n.t("wizard.create.choose_folder", fallback: "选择文件夹…")
                                            : TroveL10n.t("wizard.btn.change", fallback: "更改…")
                                    ) {
                                        if let picked = Self.chooseImportSourcesPanel() {
                                            initialImportURLs = picked
                                        }
                                    }
                                    .controlSize(.small)
                                }
                                .padding(.leading, 22)
                                .padding(.top, 2)
                            }
                        }
                    }

                    HStack(spacing: 6) {
                        Image(systemName: "checkmark.shield")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                        Text(TroveL10n.t("wizard.create.immutable_id_note", fallback: ".trovelib 包体携带不可变库 ID，日后改名或搬迁目录均不会丢失缩略图、审片与 AI 索引。"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 2)
                }
                .padding(20)
            }
            .troveSoftTopScrollEdge()

            Divider()

            HStack {
                if isCreating {
                    Text(TroveL10n.t("wizard.bg_running_hint", fallback: "可随时关闭此窗口，任务将在后台继续运行"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Button(
                    isCreating
                        ? TroveL10n.t("action.run_in_background", fallback: "后台继续")
                        : TroveL10n.t("common.cancel", fallback: "取消")
                ) {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button {
                    submitCreateManagedLibrary()
                } label: {
                    HStack(spacing: 6) {
                        if isCreating {
                            ProgressView()
                                .controlSize(.mini)
                        }
                        Text(
                            importAfterCreate
                                ? TroveL10n.t("wizard.create.submit_import", fallback: "创建并导入")
                                : TroveL10n.t("wizard.create.submit", fallback: "创建资源库")
                        )
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(isCreating || createValidationError != nil)
                .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
    }

    private var initialImportSummaryText: String {
        guard !initialImportURLs.isEmpty else {
            return TroveL10n.t("wizard.create.import_none", fallback: "未预先选择路径（创建打开后将弹出文件/文件夹选择框）")
        }
        if initialImportURLs.count == 1 {
            return TroveL10n.f("wizard.create.import_one", fallback: "已选：%@", initialImportURLs[0].lastPathComponent)
        }
        return TroveL10n.f("wizard.create.import_many", fallback: "已选 %d 个项目（首个：%@）", initialImportURLs.count, initialImportURLs[0].lastPathComponent)
    }

    private func submitCreateManagedLibrary() {
        guard createValidationError == nil, !isCreating else { return }
        let targetName = cleanCreateName
        let parentDir = createParentDir
        let wantImport = importAfterCreate
        let presetURLs = wantImport ? initialImportURLs : []

        libraryOps.startCreateManagedLibrary(
            at: parentDir,
            name: targetName,
            openAfter: true,
            initialImportURLs: presetURLs,
            openImportPanelAfterIfEmpty: wantImport && presetURLs.isEmpty,
            appState: appState
        ) { res in
            if case .success = res {
                dismiss()
            }
        }
    }

    // MARK: - Tab 2: Migrate from Eagle .library (3 Steps)

    private var migrateTabContent: some View {
        VStack(spacing: 0) {
            migrateStepHeader
            Divider()

            Group {
                switch migrateStep {
                case .selectSource:
                    migrateStep1View
                case .configureDestination:
                    migrateStep2View
                case .progressAndSummary:
                    migrateStep3View
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var migrateStepHeader: some View {
        HStack(spacing: 8) {
            ForEach(MigrateStep.allCases, id: \.rawValue) { step in
                let isCurrent = step == migrateStep
                let isCompleted = step.rawValue < migrateStep.rawValue
                HStack(spacing: 5) {
                    Image(systemName: isCompleted ? "checkmark.circle.fill" : (isCurrent ? "circle.inset.filled" : "circle"))
                        .font(.system(size: 11))
                        .foregroundStyle(isCurrent || isCompleted ? Color.accentColor : Color.secondary)
                    Text(step.shortTitle)
                        .font(.caption.weight(isCurrent ? .semibold : .regular))
                        .foregroundStyle(isCurrent ? Color.primary : Color.secondary)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    isCurrent ? Color.accentColor.opacity(0.11) : Color.clear,
                    in: Capsule()
                )

                if step != .progressAndSummary {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
            }
            Spacer()
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
        .background(Color.primary.opacity(0.025))
    }

    // MARK: Migrate Step 1: Select Source & Preflight

    private var migrateStep1View: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    AISectionHeader(
                        TroveL10n.t("wizard.migrate.s1.header", fallback: "选择源 Eagle 资源库（.library）"),
                        subtitle: TroveL10n.t("wizard.migrate.s1.subtitle", fallback: "源库全程只读，零改动")
                    )

                    AISurfaceCard {
                        HStack(spacing: 12) {
                            Image(systemName: "folder.fill")
                                .font(.system(size: 22))
                                .foregroundStyle(.orange)
                                .symbolRenderingMode(.hierarchical)
                                .frame(width: 28)

                            VStack(alignment: .leading, spacing: 2) {
                                if migrateSourcePath.isEmpty {
                                    Text(TroveL10n.t("wizard.migrate.s1.empty_title", fallback: "尚未选择 Eagle 资源库"))
                                        .font(.callout.weight(.medium))
                                    Text(TroveL10n.t("wizard.migrate.s1.empty_desc", fallback: "请选择扩展名为 .library 的 Eagle 资源库包"))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                } else {
                                    Text(URL(fileURLWithPath: migrateSourcePath).lastPathComponent)
                                        .font(.callout.weight(.semibold))
                                        .lineLimit(1)
                                    Text(migrateSourcePath)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                            }

                            Spacer(minLength: 8)

                            Button(
                                migrateSourcePath.isEmpty
                                    ? TroveL10n.t("wizard.migrate.s1.choose_btn", fallback: "选择 .library…")
                                    : TroveL10n.t("wizard.btn.replace", fallback: "更换…")
                            ) {
                                if let picked = Self.chooseEagleLibraryPanel() {
                                    selectEagleSource(path: picked.path)
                                }
                            }
                            .controlSize(.small)
                        }
                    }

                    if !migrateSourcePath.isEmpty {
                        AISectionHeader(TroveL10n.t("wizard.migrate.s1.preflight_header", fallback: "源库预检与缓存检测"))

                        if preflightInfo == nil && preflightError == nil {
                            AISurfaceCard {
                                HStack(spacing: 10) {
                                    ProgressView()
                                        .controlSize(.small)
                                    Text(TroveL10n.t("wizard.migrate.s1.probing", fallback: "正在异步读取素材统计与可继承的本地缓存…"))
                                        .font(.callout)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        } else if let err = preflightError {
                            AIWarningBanner(err)
                        } else if let info = preflightInfo {
                            AISurfaceCard(padded: false) {
                                VStack(alignment: .leading, spacing: 0) {
                                    HStack(spacing: 8) {
                                        Text(info.name)
                                            .font(.callout.weight(.semibold))
                                            .lineLimit(1)
                                        Spacer()
                                        AIStatusBadge(TroveL10n.t("wizard.migrate.s1.preflight_ok", fallback: "预检通过"), style: .active)
                                    }
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 10)

                                    AISurfaceDivider()

                                    HStack(spacing: 14) {
                                        preflightMetric(label: TroveL10n.t("wizard.metric.assets", fallback: "素材"), value: TroveFormat.count(info.itemCount))
                                        preflightMetric(label: TroveL10n.t("sidebar.section.folders", fallback: "文件夹"), value: TroveFormat.count(info.folderCount))
                                        preflightMetric(label: TroveL10n.t("sidebar.section.tags", fallback: "标签"), value: TroveFormat.count(info.tagCount))
                                        preflightMetric(label: TroveL10n.t("sidebar.section.smart_folders", fallback: "智能文件夹"), value: TroveFormat.count(info.smartFolderCount))
                                        Spacer()
                                    }
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 10)

                                    AISurfaceDivider()

                                    VStack(alignment: .leading, spacing: 6) {
                                        Text(TroveL10n.t("wizard.migrate.s1.derived_header", fallback: "检测到可自动迁入的 Trove 衍生数据"))
                                            .font(.caption.weight(.medium))
                                            .foregroundStyle(.secondary)

                                        if info.caches.hasAny {
                                            FlowLayout(spacing: 6, lineSpacing: 6) {
                                                if info.caches.hasV7Meta {
                                                    AIStatusBadge(TroveL10n.t("wizard.migrate.cache.v7", fallback: "审片与情绪板 (v7_meta)"), style: .accent)
                                                }
                                                if info.caches.hasOCR {
                                                    AIStatusBadge(TroveL10n.t("wizard.migrate.cache.ocr", fallback: "OCR 图内文字"), style: .accent)
                                                }
                                                if info.caches.hasSemantic {
                                                    AIStatusBadge(TroveL10n.t("wizard.migrate.cache.semantic", fallback: "语义搜图向量"), style: .accent)
                                                }
                                                if info.caches.hasFaceCache {
                                                    AIStatusBadge(TroveL10n.t("wizard.migrate.cache.face", fallback: "人物聚类缓存"), style: .accent)
                                                }
                                                if info.caches.hasVision {
                                                    AIStatusBadge(TroveL10n.t("wizard.migrate.cache.vision", fallback: "视觉特征缓存"), style: .accent)
                                                }
                                            }
                                        } else {
                                            Text(TroveL10n.t("wizard.migrate.s1.no_caches", fallback: "未检测到历史审片 / OCR / AI 缓存，将完整迁移所有原文件与元数据。"))
                                                .font(.caption)
                                                .foregroundStyle(.tertiary)
                                        }
                                    }
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 10)
                                }
                            }
                        }
                    } else {
                        AISectionHeader(TroveL10n.t("wizard.migrate.s1.guide_header", fallback: "安全迁移保障"))

                        AISurfaceCard(padded: false) {
                            VStack(alignment: .leading, spacing: 0) {
                                migrateFeatureRow(
                                    icon: "checkmark.shield.fill",
                                    tint: .green,
                                    title: TroveL10n.t("wizard.migrate.s1.feat1.title", fallback: "源库全程只读，零改动"),
                                    detail: TroveL10n.t("wizard.migrate.s1.feat1.desc", fallback: "迁移期间绝不修改或删除原 .library 包内文件，随时可继续在 Eagle 中打开。")
                                )
                                AISurfaceDivider()
                                migrateFeatureRow(
                                    icon: "bolt.fill",
                                    tint: .accentColor,
                                    title: TroveL10n.t("wizard.migrate.s1.feat2.title", fallback: "同盘 APFS 零额外占盘"),
                                    detail: TroveL10n.t("wizard.migrate.s1.feat2.desc", fallback: "目标目录与源库位于同一 APFS 磁盘时自动采用写时复制克隆，秒级迁移且不倍增存储空间。")
                                )
                                AISurfaceDivider()
                                migrateFeatureRow(
                                    icon: "folder.badge.gearshape",
                                    tint: .orange,
                                    title: TroveL10n.t("wizard.migrate.s1.feat3.title", fallback: "完整继承目录、标签与审片"),
                                    detail: TroveL10n.t("wizard.migrate.s1.feat3.desc", fallback: "自动迁入文件夹树、标签、星级、注释、智能文件夹及已有的 Trove 审片与 AI 缓存。")
                                )
                            }
                        }
                    }
                }
                .padding(20)
            }
            .troveSoftTopScrollEdge()

            Divider()

            HStack {
                Text(TroveL10n.t("wizard.migrate.s1.footer", fallback: "迁移不会删除或修改原 Eagle 资源库"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button(TroveL10n.t("common.cancel", fallback: "取消")) {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                Button(TroveL10n.t("wizard.btn.next", fallback: "下一步")) {
                    refreshVolumeCloneProbe()
                    migrateStep = .configureDestination
                }
                .buttonStyle(.borderedProminent)
                .disabled(!sourceRecognized)
                .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
    }

    private func preflightMetric(label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value)
                .font(.title3.weight(.semibold).monospacedDigit())
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .frame(minWidth: 64, alignment: .leading)
    }

    private func migrateFeatureRow(icon: String, tint: Color, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(tint)
                .frame(width: 20)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.callout.weight(.medium))
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    // MARK: Migrate Step 2: Destination & APFS Auto-Detection

    private var cleanMigrateDestName: String {
        Self.normalizeLibraryStem(migrateDestName, strippingExtension: "trovelib")
    }

    private var migrateDestURL: URL {
        let stem = cleanMigrateDestName.isEmpty ? "Migrated" : cleanMigrateDestName
        return migrateDestParentDir.appendingPathComponent("\(stem).trovelib", isDirectory: true)
    }

    private var migrateDestinationError: String? {
        let trimmed = migrateDestName.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return TroveL10n.t("wizard.migrate.err.empty_name", fallback: "请输入目标资源库名称")
        }
        if Self.containsIllegalFilenameChars(trimmed) || cleanMigrateDestName.hasPrefix(".") {
            return TroveL10n.t("wizard.migrate.err.illegal_chars", fallback: "目标名称包含不支持的字符")
        }
        let fm = FileManager.default
        var parentIsDir: ObjCBool = false
        let parentExists = fm.fileExists(atPath: migrateDestParentDir.path, isDirectory: &parentIsDir)
        if parentExists {
            if !parentIsDir.boolValue {
                return TroveL10n.t("wizard.err.not_folder", fallback: "所选存放路径不是文件夹，请重新选择存放位置")
            }
        } else if !appState.cloudProvider.canAutoCreateCloudParentDirectory(migrateDestParentDir) {
            return TroveL10n.t("wizard.migrate.err.parent_missing", fallback: "目标父目录不存在，请重新选择存放位置")
        }
        let dstPath = migrateDestURL.path
        if fm.fileExists(atPath: dstPath) {
            return TroveL10n.f("wizard.migrate.err.exists", fallback: "目标位置已存在「%@」，请更换名称或目录", migrateDestURL.lastPathComponent)
        }
        if !migrateSourcePath.isEmpty {
            let srcCanon = ImportPipelineController.canonicalNormalizedPath(URL(fileURLWithPath: migrateSourcePath))
            let dstCanon = ImportPipelineController.canonicalNormalizedPath(migrateDestURL)
            if dstCanon == srcCanon || dstCanon.hasPrefix(srcCanon + "/") || srcCanon.hasPrefix(dstCanon + "/") {
                return TroveL10n.t("wizard.migrate.err.overlap", fallback: "目标路径不能与源 Eagle 资源库重叠或嵌套")
            }
        }
        return nil
    }

    private var migrateStep2View: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    AISectionHeader(TroveL10n.t("wizard.migrate.s2.dest_header", fallback: "目标原生资源库位置"))

                    AISurfaceCard(padded: false) {
                        VStack(alignment: .leading, spacing: 0) {
                            HStack(spacing: 12) {
                                Text(TroveL10n.t("wizard.migrate.s2.name_label", fallback: "新库名称"))
                                    .font(.callout.weight(.medium))
                                    .frame(minWidth: 80, alignment: .leading)
                                TextField(TroveL10n.t("wizard.migrate.s2.name_placeholder", fallback: "目标资源库名称"), text: $migrateDestName)
                                    .textFieldStyle(.roundedBorder)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)

                            AISurfaceDivider()

                            HStack(spacing: 12) {
                                Text(TroveL10n.t("wizard.field.location", fallback: "存放位置"))
                                    .font(.callout.weight(.medium))
                                    .frame(minWidth: 80, alignment: .leading)
                                Text(Self.abbreviatedPath(migrateDestParentDir.path))
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer(minLength: 6)
                                Button(TroveL10n.t("wizard.btn.choose_location", fallback: "选择位置…")) {
                                    if let chosen = Self.chooseDirectoryPanel(
                                        message: TroveL10n.t("wizard.migrate.s2.panel_msg", fallback: "选择迁移后素材库的存放目录（同盘迁移无需额外占盘）"),
                                        initialDir: migrateDestParentDir
                                    ) {
                                        migrateDestParentDir = chosen
                                        userOverrodeFileMode = false
                                        refreshVolumeCloneProbe()
                                    }
                                }
                                .controlSize(.small)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)

                            AISurfaceDivider()

                            HStack(spacing: 12) {
                                Text(TroveL10n.t("wizard.migrate.s2.target_path", fallback: "目标路径"))
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.secondary)
                                    .frame(minWidth: 80, alignment: .leading)
                                Text(migrateDestURL.path)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 9)
                        }
                    }

                    if let err = migrateDestinationError {
                        AIWarningBanner(err)
                    }

                    AISectionHeader(TroveL10n.t("wizard.migrate.s2.mode_header", fallback: "文件迁移方式")) {
                        if volumeProbe.canCloneSameVolume {
                            AIStatusBadge(TroveL10n.t("wizard.migrate.s2.badge_apfs", fallback: "同盘瞬时 · 0 B 额外占盘"), style: .active)
                        } else {
                            AIStatusBadge(TroveL10n.t("wizard.migrate.s2.badge_copy", fallback: "跨卷 · 独立副本"), style: .neutral)
                        }
                    }

                    AISurfaceCard(padded: false) {
                        VStack(alignment: .leading, spacing: 0) {
                            HStack(alignment: .top, spacing: 10) {
                                Image(systemName: selectedFileMode == .clonefile ? "bolt.fill" : (selectedFileMode == .hardlink ? "link" : "doc.on.doc.fill"))
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundStyle(selectedFileMode == .clonefile ? Color.green : Color.accentColor)
                                    .frame(width: 20)
                                    .padding(.top, 2)

                                VStack(alignment: .leading, spacing: 3) {
                                    Text(fileModeHeadline(selectedFileMode))
                                        .font(.callout.weight(.semibold))
                                    Text(fileModeDescription(selectedFileMode))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 11)

                            AISurfaceDivider()

                            Toggle(isOn: $migrateAICache) {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(TroveL10n.t("wizard.migrate.s2.inherit_ai", fallback: "自动继承审片、情绪板、OCR 与 AI 本地索引"))
                                        .font(.callout)
                                    Text(TroveL10n.t("wizard.migrate.s2.inherit_ai_desc", fallback: "无需重新扫描语义向量或人物聚类，原库缓存保持完整"))
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .toggleStyle(.switch)
                            .controlSize(.small)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)

                            AISurfaceDivider()

                            DisclosureGroup(isExpanded: $showAdvancedMigrateOptions) {
                                VStack(alignment: .leading, spacing: 10) {
                                    VStack(alignment: .leading, spacing: 6) {
                                        Text(TroveL10n.t("wizard.migrate.s2.copy_strategy", fallback: "底层搬运策略"))
                                            .font(.caption.weight(.medium))
                                            .foregroundStyle(.secondary)

                                        migrationFileModeRadioOption(
                                            mode: .clonefile,
                                            title: volumeProbe.canCloneSameVolume
                                                ? TroveL10n.t("wizard.migrate.s2.opt_clone_rec", fallback: "APFS 写时复制克隆（clonefile · 推荐）")
                                                : TroveL10n.t("wizard.migrate.s2.opt_clone_need", fallback: "APFS 写时复制克隆（需与源库位于同一 APFS 卷）"),
                                            enabled: volumeProbe.canCloneSameVolume,
                                            disabledHelp: TroveL10n.t("wizard.migrate.s2.opt_clone_disabled", fallback: "源库与目标位于不同卷或文件系统不支持 APFS 克隆，无法使用 clonefile")
                                        )

                                        migrationFileModeRadioOption(
                                            mode: .copy,
                                            title: TroveL10n.t("wizard.migrate.s2.opt_copy", fallback: "安全完整复制（copy）"),
                                            enabled: true,
                                            disabledHelp: nil
                                        )

                                        migrationFileModeRadioOption(
                                            mode: .hardlink,
                                            title: volumeProbe.sameVolume
                                                ? TroveL10n.t("wizard.migrate.s2.opt_hl_ok", fallback: "硬链接（hardlink · 同卷 0 占盘，共享文件实体）")
                                                : TroveL10n.t("wizard.migrate.s2.opt_hl_need", fallback: "硬链接（需与源库位于同一磁盘卷）"),
                                            enabled: volumeProbe.sameVolume,
                                            disabledHelp: TroveL10n.t("wizard.migrate.s2.opt_hl_disabled", fallback: "硬链接仅支持源库与目标位于同一磁盘卷")
                                        )
                                    }

                                    Toggle(isOn: $verifySHA256) {
                                        Text(TroveL10n.t("wizard.migrate.s2.verify_sha", fallback: "启用 SHA-256 逐文件完整性校验（增加迁移耗时）"))
                                            .font(.caption)
                                    }
                                    .toggleStyle(.switch)
                                    .controlSize(.mini)
                                }
                                .padding(.top, 8)
                            } label: {
                                Text(TroveL10n.t("wizard.migrate.s2.advanced", fallback: "高级选项（硬链接 / SHA-256 校验）"))
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                        }
                    }
                }
                .padding(20)
            }
            .troveSoftTopScrollEdge()

            Divider()

            HStack {
                Button(TroveL10n.t("wizard.btn.prev", fallback: "上一步")) {
                    migrateStep = .selectSource
                }
                Spacer()
                Button(TroveL10n.t("common.cancel", fallback: "取消")) {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                Button(TroveL10n.t("wizard.migrate.s2.start_btn", fallback: "开始迁移")) {
                    startEagleMigration()
                }
                .buttonStyle(.borderedProminent)
                .disabled(migrateDestinationError != nil)
                .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
    }

    private func migrationFileModeRadioOption(
        mode: MigrationFileCopyMode,
        title: String,
        enabled: Bool,
        disabledHelp: String?
    ) -> some View {
        let isSelected = (selectedFileMode == mode)
        return Button {
            guard enabled else { return }
            userOverrodeFileMode = true
            selectedFileMode = mode
        } label: {
            HStack(spacing: 6) {
                Image(systemName: isSelected ? "largecircle.fill.circle" : "circle")
                    .font(.system(size: 12))
                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                Text(title)
                    .font(.caption)
                    .foregroundStyle(enabled ? Color.primary : Color.secondary)
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1.0 : 0.48)
        .help(enabled ? "" : (disabledHelp ?? ""))
    }

    private func fileModeHeadline(_ mode: MigrationFileCopyMode) -> String {
        switch mode {
        case .clonefile:
            return TroveL10n.t("wizard.migrate.mode.clone_head", fallback: "同盘瞬时克隆（0 B 额外占盘，原库保持不动）")
        case .copy:
            return TroveL10n.t("model.migrate.copy", fallback: "安全完整复制")
        case .hardlink:
            return TroveL10n.t("wizard.migrate.mode.hl_head", fallback: "同卷硬链接（0 B 额外占盘）")
        }
    }

    private func fileModeDescription(_ mode: MigrationFileCopyMode) -> String {
        switch mode {
        case .clonefile:
            let vol = volumeProbe.sourceVolumeName.map {
                TroveL10n.f("wizard.migrate.mode.vol_named", fallback: "磁盘「%@」", $0)
            } ?? TroveL10n.t("wizard.migrate.mode.vol_same_apfs", fallback: "同一磁盘")
            return TroveL10n.f("wizard.migrate.mode.clone_desc", fallback: "源库与目标位于 %@，系统原生瞬时克隆不占用额外空间，之后修改新库也不会影响原 Eagle 资源库。", vol)
        case .copy:
            return volumeProbe.sameVolume
                ? TroveL10n.t("wizard.migrate.mode.copy_same_desc", fallback: "为所有素材原文件创建独立副本，原 Eagle 资源库保持只读不变。")
                : TroveL10n.t("wizard.migrate.mode.copy_cross_desc", fallback: "源库与目标位于不同磁盘，将创建独立完整副本，原 Eagle 资源库保持只读不变。")
        case .hardlink:
            return TroveL10n.t("wizard.migrate.mode.hl_desc", fallback: "同卷硬链接不占额外空间；两库共享底层文件实体，外部原地修改文件内容时会同步生效。")
        }
    }

    // MARK: Migrate Step 3: Live Progress, Cancel & Parity Summary

    private var migrateStep3View: some View {
        let snap = migrateSnapshot
        let isDone = (snap?.isDone == true) || (migrateStartError != nil)
        let succeeded = (snap?.succeeded == true) && (migrateStartError == nil)
        let cancelled = (snap?.cancelled == true)

        return VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let startErr = migrateStartError {
                        AIWarningBanner(startErr)
                    } else if let snap {
                        if !isDone {
                            migrationRunningCard(snap)
                        } else if succeeded {
                            migrationSuccessCard(snap)
                        } else if cancelled {
                            migrationCancelledCard
                        } else {
                            migrationFailedCard(snap)
                        }
                    } else {
                        AISurfaceCard {
                            HStack(spacing: 10) {
                                ProgressView()
                                    .controlSize(.small)
                                Text(TroveL10n.t("wizard.migrate.s3.init", fallback: "正在初始化迁移任务…"))
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .padding(20)
            }
            .troveSoftTopScrollEdge()

            Divider()

            HStack(spacing: 10) {
                if !isDone {
                    Text(TroveL10n.t("wizard.migrate.s3.bg_note", fallback: "可随时关闭窗口，迁移将在后台安全持续并写入 .migrating 临时目录"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                    Spacer()
                    Button(
                        isCancellingMigration
                            ? TroveL10n.t("wizard.migrate.s3.cancelling_btn", fallback: "正在取消并清理…")
                            : TroveL10n.t("wizard.migrate.s3.cancel_btn", fallback: "取消迁移")
                    ) {
                        cancelActiveMigration()
                    }
                    .buttonStyle(.bordered)
                    .disabled(isCancellingMigration)

                    Button(TroveL10n.t("action.run_in_background", fallback: "后台继续")) {
                        dismiss()
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.cancelAction)
                } else if succeeded {
                    Button(TroveL10n.t("action.reveal_finder", fallback: "在 Finder 中显示")) {
                        let p = finalMigratedPath.isEmpty ? migrateDestURL.path : finalMigratedPath
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: p)])
                    }
                    .buttonStyle(.bordered)
                    Spacer()
                    Button(TroveL10n.t("common.close", fallback: "关闭")) {
                        dismiss()
                    }
                    .keyboardShortcut(.cancelAction)
                    Button(TroveL10n.t("wizard.migrate.s3.open_now", fallback: "立即打开新资源库")) {
                        let p = finalMigratedPath.isEmpty ? migrateDestURL.path : finalMigratedPath
                        libraryOps.resetEagleMigrationIfIdle()
                        dismiss()
                        appState.openLibrary(path: p)
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                } else {
                    Button(TroveL10n.t("wizard.migrate.s3.back_edit", fallback: "返回修改配置")) {
                        libraryOps.resetEagleMigrationIfIdle()
                        migrateStep = .configureDestination
                    }
                    .buttonStyle(.bordered)
                    Spacer()
                    Button(TroveL10n.t("common.close", fallback: "关闭")) {
                        dismiss()
                    }
                    .buttonStyle(.bordered)
                    .keyboardShortcut(.cancelAction)
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .troveOnChange(of: snap?.succeeded ?? false) { _, didSucceed in
            if didSucceed && migrationElapsedSeconds == nil, let started = migrationStartedAt {
                migrationElapsedSeconds = max(0.05, Date().timeIntervalSince(started))
            }
        }
    }

    private var formattedMigrationDuration: String {
        guard let elapsed = migrationElapsedSeconds else {
            return TroveL10n.t("wizard.migrate.s3.duration_instant", fallback: "已完成")
        }
        if elapsed < 60.0 {
            return TroveL10n.f("wizard.migrate.s3.duration_sec", fallback: "%.1f 秒", max(0.1, elapsed))
        }
        let mins = Int(elapsed) / 60
        let secs = Int(elapsed) % 60
        return TroveL10n.f("wizard.migrate.s3.duration_min_sec", fallback: "%d 分 %d 秒", mins, secs)
    }

    private func migrationRunningCard(_ snap: MigrationPollSnapshot) -> some View {
        let pct = Int((snap.fraction * 100.0).rounded())
        return AISurfaceCard {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(
                            isCancellingMigration
                                ? TroveL10n.t("wizard.migrate.s3.cancelling_title", fallback: "正在取消并清理临时目录…")
                                : friendlyMigrationPhaseTitle(snap)
                        )
                            .font(.callout.weight(.semibold))
                        if !snap.message.isEmpty {
                            Text(snap.message)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                    }
                    Spacer()
                    if snap.totalItems > 0 {
                        Text("\(pct)%")
                            .font(.title3.weight(.semibold).monospacedDigit())
                            .foregroundStyle(Color.accentColor)
                    }
                }

                if snap.totalItems > 0 {
                    ProgressView(value: min(1.0, max(0.0, snap.fraction)))
                        .progressViewStyle(.linear)
                } else {
                    ProgressView()
                        .progressViewStyle(.linear)
                }

                HStack(spacing: 14) {
                    if snap.totalItems > 0 {
                        Text(TroveL10n.f("wizard.migrate.s3.stat_progress", fallback: "进度 %@ / %@", TroveFormat.count(snap.processedItems), TroveFormat.count(snap.totalItems)))
                    }
                    if snap.clonedFiles > 0 {
                        Text(TroveL10n.f("wizard.migrate.s3.stat_cloned", fallback: "APFS 克隆 %@", TroveFormat.count(snap.clonedFiles)))
                    }
                    if snap.copiedFiles > 0 {
                        Text(TroveL10n.f("wizard.migrate.s3.stat_copied", fallback: "复制 %@", TroveFormat.count(snap.copiedFiles)))
                    }
                    if snap.hardlinkedFiles > 0 {
                        Text(TroveL10n.f("wizard.migrate.s3.stat_hl", fallback: "硬链 %@", TroveFormat.count(snap.hardlinkedFiles)))
                    }
                    if snap.skippedFiles > 0 {
                        Text(TroveL10n.f("wizard.migrate.s3.stat_skipped", fallback: "跳过 %@", TroveFormat.count(snap.skippedFiles)))
                    }
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            }
        }
    }

    private func migrationSuccessCard(_ snap: MigrationPollSnapshot) -> some View {
        let dstDisplay = (snap.dstPath?.isEmpty == false ? snap.dstPath! : finalMigratedPath)
        let migratedItemsCount = max(snap.processedItems, snap.totalItems)
        let isZeroExtraDisk = snap.copiedFiles == 0 && (snap.clonedFiles > 0 || snap.hardlinkedFiles > 0 || migratedItemsCount == 0)
        let extraDiskLabel: String = isZeroExtraDisk
            ? TroveL10n.t("wizard.migrate.s3.zero_disk", fallback: "0 B")
            : TroveL10n.f("wizard.migrate.s3.copied_disk", fallback: "独立副本 %@ 项", TroveFormat.count(snap.copiedFiles))

        return VStack(alignment: .leading, spacing: 12) {
            AISurfaceCard(padded: false) {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 12) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 22))
                            .foregroundStyle(.green)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(TroveL10n.t("wizard.migrate.s3.done_title", fallback: "迁移完成 · 核对一致"))
                                .font(.callout.weight(.semibold))
                            Text(dstDisplay)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        Spacer()
                        AIStatusBadge(TroveL10n.t("wizard.migrate.s3.done_badge", fallback: "原生库就绪"), style: .active)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)

                    AISurfaceDivider()

                    // 4-Metric Reassurance Grid: Count · Duration · Extra Disk · Original Status
                    HStack(spacing: 16) {
                        preflightMetric(
                            label: TroveL10n.t("wizard.migrate.s3.m_migrated", fallback: "迁移条数"),
                            value: TroveFormat.count(migratedItemsCount)
                        )
                        preflightMetric(
                            label: TroveL10n.t("wizard.migrate.s3.m_duration", fallback: "用时"),
                            value: formattedMigrationDuration
                        )
                        preflightMetric(
                            label: TroveL10n.t("wizard.migrate.s3.m_extra_disk", fallback: "额外占盘"),
                            value: extraDiskLabel
                        )
                        preflightMetric(
                            label: TroveL10n.t("wizard.migrate.s3.m_original", fallback: "原库状态"),
                            value: TroveL10n.t("wizard.migrate.s3.m_untouched", fallback: "原库未改动")
                        )
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)

                    AISurfaceDivider()

                    HStack(spacing: 16) {
                        Label(TroveL10n.f("wizard.migrate.s3.lbl_folders", fallback: "文件夹 %@", TroveFormat.count(snap.folderCount)), systemImage: "folder")
                        Label(TroveL10n.f("wizard.migrate.s3.lbl_tags", fallback: "标签 %@", TroveFormat.count(snap.tagCount)), systemImage: "tag")
                        Label(TroveL10n.f("wizard.migrate.s3.lbl_smarts", fallback: "智能文件夹 %@", TroveFormat.count(snap.smartFolderCount)), systemImage: "sparkles.rectangle.stack")
                        if snap.skippedFiles > 0 {
                            Label(TroveL10n.f("wizard.migrate.s3.stat_skipped", fallback: "跳过 %@", TroveFormat.count(snap.skippedFiles)), systemImage: "arrow.uturn.forward")
                        }
                    }
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)

                    AISurfaceDivider()

                    VStack(alignment: .leading, spacing: 6) {
                        Text(TroveL10n.t("wizard.migrate.s3.inherited_header", fallback: "审片、OCR 与本地索引继承"))
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                        FlowLayout(spacing: 6, lineSpacing: 6) {
                            if snap.v7MetaMigrated {
                                AIStatusBadge(TroveL10n.t("wizard.migrate.s3.inh_v7", fallback: "已继承审片与情绪板"), style: .active)
                            }
                            if snap.ocrMigratedCount > 0 {
                                AIStatusBadge(TroveL10n.f("wizard.migrate.s3.inh_ocr", fallback: "已继承 OCR %@ 条", TroveFormat.count(snap.ocrMigratedCount)), style: .active)
                            }
                            if snap.aiCacheMigrated {
                                AIStatusBadge(TroveL10n.t("wizard.migrate.s3.inh_ai", fallback: "已继承本地索引"), style: .active)
                            }
                            if !snap.v7MetaMigrated && snap.ocrMigratedCount == 0 && !snap.aiCacheMigrated {
                                AIStatusBadge(TroveL10n.t("wizard.migrate.s3.inh_none", fallback: "纯素材迁移（无历史缓存）"), style: .neutral)
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                }
            }

            HStack(spacing: 8) {
                Image(systemName: "lock.shield")
                    .font(.caption)
                    .foregroundStyle(.green)
                Text(TroveL10n.t("wizard.migrate.s3.untouched_note", fallback: "原 Eagle 资源库保持原样未作改动，可先在新库中浏览核对，再决定是否归档原库。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 2)
        }
    }

    private var migrationCancelledCard: some View {
        AISurfaceCard {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "stop.circle.fill")
                    .font(.system(size: 20))
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 4) {
                    Text(TroveL10n.t("wizard.migrate.s3.cancelled_title", fallback: "已取消迁移"))
                        .font(.callout.weight(.semibold))
                    Text(TroveL10n.t("wizard.migrate.s3.cancelled_desc", fallback: "已自动清理所有 .migrating 临时文件，原 Eagle 资源库未受任何改动。"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func migrationFailedCard(_ snap: MigrationPollSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            AIWarningBanner(snap.errorMessage ?? TroveL10n.t("wizard.migrate.s3.failed_default", fallback: "迁移未能完成，已自动清理临时目录。"))
            Text(TroveL10n.t("wizard.migrate.s3.failed_hint", fallback: "请检查目标磁盘剩余空间与目录权限后返回重试；原 Eagle 资源库未受任何影响。"))
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 2)
        }
    }

    private func friendlyMigrationPhaseTitle(_ snap: MigrationPollSnapshot) -> String {
        switch snap.phase.lowercased() {
        case "scanning", "scan", "reading", "prepare", "preparing":
            return TroveL10n.t("wizard.migrate.phase.scan", fallback: "正在读取 Eagle 资源库元数据…")
        case "cloning_media", "cloning", "copying", "files", "media":
            switch selectedFileMode {
            case .clonefile: return TroveL10n.t("wizard.migrate.phase.clone", fallback: "正在无损迁移媒体原文件…")
            case .hardlink: return TroveL10n.t("wizard.migrate.phase.hl", fallback: "正在链接媒体原文件…")
            case .copy: return TroveL10n.t("wizard.migrate.phase.copy", fallback: "正在复制媒体原文件…")
            }
        case "probing_metadata", "probing", "metadata":
            return TroveL10n.t("wizard.migrate.phase.probe", fallback: "正在读取素材尺寸、色彩与拍摄信息…")
        case "writing_catalog", "sqlite", "writing", "catalog", "db":
            return TroveL10n.t("wizard.migrate.phase.catalog", fallback: "正在建立素材索引与元数据…")
        case "migrating_state", "state", "caches", "ai_cache", "v7_meta":
            return TroveL10n.t("wizard.migrate.phase.state", fallback: "正在继承审片、OCR 与 AI 本地索引…")
        case "verify", "verifying", "checkpoint", "committing", "commit":
            return TroveL10n.t("wizard.migrate.phase.verify", fallback: "正在执行源/目标对拍校验与原子提交…")
        default:
            return TroveL10n.t("wizard.migrate.phase.default", fallback: "正在迁移资源库…")
        }
    }

    // MARK: Migration Actions & Preflight Helpers

    private func selectEagleSource(path: String) {
        let stdPath = URL(fileURLWithPath: path).standardizedFileURL.path
        migrateSourcePath = stdPath
        preflightInfo = nil
        preflightError = nil
        preflightTask?.cancel()

        let srcURL = URL(fileURLWithPath: stdPath, isDirectory: true)
        let defaultParent = srcURL.deletingLastPathComponent()
        migrateDestParentDir = defaultParent
        let rawStem = Self.normalizeLibraryStem(srcURL.deletingPathExtension().lastPathComponent, strippingExtension: "library")
        let baseName = rawStem.isEmpty ? "Migrated" : rawStem
        migrateDestName = Self.suggestNonConflictingName(base: baseName, in: defaultParent, ext: "trovelib")
        userOverrodeFileMode = false
        refreshVolumeCloneProbe()

        sourceRecognized = false
        let stateRootPath = TrovePaths.stateRoot().path
        preflightTask = Task.detached(priority: .userInitiated) {
            let recognized = Self.isEagleSource(srcURL)
            await MainActor.run {
                guard !Task.isCancelled, self.migrateSourcePath == stdPath else { return }
                self.sourceRecognized = recognized
                if !recognized {
                    self.preflightError = TroveL10n.t("wizard.migrate.err.not_eagle", fallback: "所选路径不是有效的 Eagle .library 资源库（需要包含 metadata.json 与 images/ 目录）")
                }
            }
            guard recognized, !Task.isCancelled else { return }
            let info = Self.eagleStatistics(path: stdPath, stateDir: stateRootPath)
            await MainActor.run {
                guard !Task.isCancelled, self.migrateSourcePath == stdPath else { return }
                self.preflightInfo = info
            }
        }
    }

    private func refreshVolumeCloneProbe() {
        guard !migrateSourcePath.isEmpty else { return }
        let srcURL = URL(fileURLWithPath: migrateSourcePath, isDirectory: true)
        let probe = Self.detectVolumeCloneCompatibility(sourceURL: srcURL, destinationParentURL: migrateDestParentDir)
        volumeProbe = probe

        if !userOverrodeFileMode {
            selectedFileMode = probe.canCloneSameVolume ? .clonefile : .copy
        } else {
            if selectedFileMode == .clonefile && !probe.canCloneSameVolume {
                selectedFileMode = .copy
            } else if selectedFileMode == .hardlink && !probe.sameVolume {
                selectedFileMode = .copy
            }
        }
    }

    private func startEagleMigration() {
        guard migrateDestinationError == nil, !migrateSourcePath.isEmpty else { return }
        migrationStartedAt = Date()
        migrationElapsedSeconds = nil
        let opts = MigrationStartOptions(
            fileMode: selectedFileMode,
            migrateAICache: migrateAICache,
            verifySHA256: verifySHA256,
            dryRun: false
        )
        migrateStep = .progressAndSummary
        libraryOps.startEagleMigration(
            sourcePath: migrateSourcePath,
            destinationParentDir: migrateDestParentDir,
            destinationURL: migrateDestURL,
            options: opts,
            appState: appState
        )
    }

    private func cancelActiveMigration() {
        libraryOps.cancelEagleMigration()
    }

    // MARK: - Tab 3: Mount In-Place Folder (M3 Live)

    private var effectiveMountIgnoreGlobs: [String] {
        var out = InPlaceMountOptions.defaultIgnoreGlobs
        let extras = mountExtraIgnoresDraft
            .split(whereSeparator: { $0 == "," || $0 == "，" || $0 == "\n" })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        var seen = Set(out)
        for item in extras where seen.insert(item).inserted {
            out.append(item)
        }
        return out
    }

    private var validMountNormalizedPath: String? {
        if case .valid(let norm) = mountValidation {
            return norm
        }
        return nil
    }

    private var isSelectedMountNetworkVolume: Bool {
        if mountNetProfile == .off { return false }
        if mountNetProfile == .on { return true }
        return mountVolumeProbe?.isNetworkVolume == true
    }

    private var mountInPlaceTabContent: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    AISectionHeader(
                        TroveL10n.t("wizard.mount.header", fallback: "挂载本地文件夹（原位模式）"),
                        subtitle: TroveL10n.t("wizard.mount.subtitle", fallback: "零拷贝 · 零私有文件污染 · 实时增量对账")
                    ) {
                        LibraryKindBadge(kind: .inPlaceFolder, compact: false)
                    }

                    if let result = mountSuccessResult {
                        mountInPlaceSuccessCard(result)
                    } else {
                        mountInPlaceConfigBody
                    }
                }
                .padding(20)
            }
            .troveSoftTopScrollEdge()

            Divider()

            HStack(spacing: 10) {
                if let result = mountSuccessResult {
                    Button(TroveL10n.t("action.reveal_finder", fallback: "在 Finder 中显示")) {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: result.path)])
                    }
                    .buttonStyle(.bordered)
                    Spacer()
                    Button(TroveL10n.t("wizard.mount.start_browse", fallback: "开始浏览")) {
                        dismiss()
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                } else {
                    Text(
                        isMountingInPlace
                            ? TroveL10n.t("wizard.mount.bg_hint", fallback: "可随时关闭此窗口，首扫将在后台持续完成")
                            : TroveL10n.t("wizard.mount.sysdir_guard", fallback: "系统目录（/、/System、/Applications、~ 根目录）受防呆保护不可挂载")
                    )
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                    Button(
                        isMountingInPlace
                            ? TroveL10n.t("action.run_in_background", fallback: "后台继续")
                            : TroveL10n.t("common.cancel", fallback: "取消")
                    ) {
                        dismiss()
                    }
                    .keyboardShortcut(.cancelAction)

                    Button {
                        submitMountInPlaceFolder()
                    } label: {
                        HStack(spacing: 6) {
                            if isMountingInPlace {
                                ProgressView()
                                    .controlSize(.mini)
                            }
                            Text(
                                isMountingInPlace
                                    ? TroveL10n.t("wizard.mount.scanning", fallback: "正在首扫索引…")
                                    : TroveL10n.t("wizard.mount.submit", fallback: "挂载并扫描")
                            )
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(isMountingInPlace || validMountNormalizedPath == nil)
                    .keyboardShortcut(.defaultAction)
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
    }

    @ViewBuilder
    private var mountInPlaceConfigBody: some View {
        AISurfaceCard(padded: false) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 12) {
                    Image(systemName: "folder.badge.gearshape")
                        .font(.system(size: 22))
                        .foregroundStyle(.teal)
                        .symbolRenderingMode(.hierarchical)
                        .frame(width: 28)

                    VStack(alignment: .leading, spacing: 2) {
                        if mountSelectedPath.isEmpty {
                            Text(TroveL10n.t("wizard.mount.empty_title", fallback: "尚未选择本地文件夹"))
                                .font(.callout.weight(.medium))
                            Text(TroveL10n.t("wizard.mount.empty_desc", fallback: "支持本地摄影、3D 或设计工程目录；若选到 .trovelib / .library 将自动引导打开或迁移"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        } else {
                            HStack(spacing: 6) {
                                Text(URL(fileURLWithPath: mountSelectedPath).lastPathComponent)
                                    .font(.callout.weight(.semibold))
                                    .lineLimit(1)
                                if isSelectedMountNetworkVolume {
                                    AIStatusBadge(
                                        TroveL10n.t("wizard.mount.nas_badge", fallback: "网络卷 · NAS"),
                                        style: .accent
                                    )
                                }
                            }
                            Text(Self.abbreviatedPath(mountSelectedPath))
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }

                    Spacer(minLength: 8)

                    Button(
                        mountSelectedPath.isEmpty
                            ? TroveL10n.t("wizard.mount.choose_btn", fallback: "选择目录…")
                            : TroveL10n.t("wizard.btn.replace", fallback: "更换…")
                    ) {
                        if let picked = Self.chooseInPlaceFolderPanel(
                            initialDir: mountSelectedPath.isEmpty
                                ? Self.defaultPicturesDirectory()
                                : URL(fileURLWithPath: mountSelectedPath, isDirectory: true)
                        ) {
                            selectInPlaceMountFolder(path: picked.path)
                        }
                    }
                    .controlSize(.small)
                    .disabled(isMountingInPlace)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 11)

                if validMountNormalizedPath != nil {
                    AISurfaceDivider()

                    HStack(spacing: 12) {
                        Text(TroveL10n.t("wizard.mount.display_name", fallback: "显示名称"))
                            .font(.callout.weight(.medium))
                            .frame(minWidth: 72, alignment: .leading)
                        TextField(TroveL10n.t("wizard.mount.display_name_ph", fallback: "默认使用文件夹名（不改磁盘目录名）"), text: $mountDisplayName)
                            .textFieldStyle(.roundedBorder)
                            .disabled(isMountingInPlace)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                }
            }
        }

        if let validation = mountValidation {
            switch validation {
            case .valid:
                EmptyView()
            case .forbiddenSystemDirectory(let msg):
                AIWarningBanner(msg)
            case .invalid(let msg):
                AIWarningBanner(msg)
            case .existingLibrary(let kind, let libPath):
                mountExistingLibraryGuidanceCard(kind: kind, path: libPath)
            }
        }

        if let mountError, !mountError.isEmpty {
            AIWarningBanner(mountError)
        }

        if validMountNormalizedPath != nil && isSelectedMountNetworkVolume {
            AISurfaceCard {
                HStack(alignment: .top, spacing: 9) {
                    Image(systemName: "externaldrive.connected.to.line.below")
                        .font(.callout)
                        .foregroundStyle(.teal)
                        .padding(.top, 1)
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(TroveL10n.t("wizard.mount.nas_title", fallback: "网络卷模式 · 本地索引缓存在本机，低延迟对账"))
                                .font(.callout.weight(.semibold))
                            if let fs = mountVolumeProbe?.fsType, !fs.isEmpty {
                                Text(fs.uppercased())
                                    .font(.caption2.monospaced().weight(.semibold))
                                    .foregroundStyle(.teal)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1.5)
                                    .background(Color.teal.opacity(0.12), in: Capsule())
                            }
                        }
                        if let server = mountVolumeProbe?.serverDisplayName, !server.isEmpty {
                            Text(server)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        Text(TroveL10n.t("wizard.mount.nas_desc", fallback: "检测到 SMB / NFS / NAS 网络共享卷：目录索引与缩略图独立缓存在本机 Application Support，自动启用低 RTT 增量对账与离线只读保护，绝不向 NAS 写入私有文件。"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }

        if let norm = validMountNormalizedPath,
           appState.cloudProvider.isUbiquitousPath(URL(fileURLWithPath: norm, isDirectory: true))
        {
            AISurfaceCard {
                HStack(alignment: .top, spacing: 9) {
                    Image(systemName: "icloud.fill")
                        .font(.callout)
                        .foregroundStyle(Color.accentColor)
                        .padding(.top, 1)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(TroveL10n.t("wizard.mount.icloud_title", fallback: "检测到 iCloud Drive 目录 · 已启用无损云端占位扫描"))
                            .font(.callout.weight(.semibold))
                        Text(TroveL10n.t("wizard.mount.icloud_desc", fallback: "扫描时不会触发批量下载，已优化空间的 .icloud / dataless 文件将自动标记为「仅云端」而非缺失；索引仍保留在本地 Application Support，100% 零目录污染。"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }

        AISurfaceCard(padded: false) {
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 7) {
                    HStack(spacing: 6) {
                        Image(systemName: "line.3.horizontal.decrease.circle")
                            .font(.caption)
                            .foregroundStyle(.teal)
                        Text(TroveL10n.t("wizard.mount.ignore_header", fallback: "自动忽略列表预览"))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(TroveL10n.t("wizard.mount.ignore_sub", fallback: "自动跳过版本库、依赖与隐藏项"))
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }

                    FlowLayout(spacing: 6, lineSpacing: 6) {
                        ForEach(InPlaceMountOptions.defaultIgnoreGlobs, id: \.self) { pattern in
                            Text(Self.friendlyIgnoreGlobLabel(pattern))
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(Color.primary.opacity(0.06), in: Capsule())
                                .overlay(
                                    Capsule()
                                        .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5)
                                )
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)

                AISurfaceDivider()

                HStack(spacing: 10) {
                    Text(TroveL10n.t("wizard.mount.extra_ignore", fallback: "额外忽略"))
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 64, alignment: .leading)
                    TextField(TroveL10n.t("wizard.mount.extra_ignore_ph", fallback: "可选，逗号分隔（如 build, dist, *.tmp）"), text: $mountExtraIgnoresDraft)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)
                        .disabled(isMountingInPlace)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)

                AISurfaceDivider()

                HStack(spacing: 10) {
                    Text(TroveL10n.t("wizard.mount.net_profile.label", fallback: "网络卷策略"))
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 64, alignment: .leading)
                    WizardSegmentedControl(
                        segments: NetworkVolumeProfileMode.allCases.map { mode in
                            WizardSegmentedControl.Segment(value: mode, label: mode.label)
                        },
                        selection: $mountNetProfile,
                        equalWidth: true,
                        animationsEnabled: appState.displayOptions.enableAnimations,
                        accessibilityLabelText: TroveL10n.t("wizard.mount.net_profile.label", fallback: "网络卷策略")
                    )
                    .disabled(isMountingInPlace)
                    .help(TroveL10n.t("wizard.mount.net_profile.help", fallback: "按网络卷策略处理此目录：「自动」识别 SMB/NFS；「始终开启」强制低 RTT 对账与定时轮询；「关闭」按常规本地盘处理。"))
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
            }
        }

        AISurfaceCard(padded: false) {
            VStack(alignment: .leading, spacing: 0) {
                inPlaceFeatureRow(
                    icon: "externaldrive.badge.checkmark",
                    title: TroveL10n.t("wizard.mount.feat1.title", fallback: "零拷贝 · 100% 零目录污染承诺"),
                    detail: TroveL10n.t("wizard.mount.feat1.desc", fallback: "索引库独立存放在 Application Support/Trove/inplace/，绝不向原目录写入任何私有文件或隐藏目录。")
                )
                AISurfaceDivider()
                inPlaceFeatureRow(
                    icon: "arrow.triangle.swap",
                    title: TroveL10n.t("wizard.mount.feat2.title", fallback: "移动/改名自动追踪 · 物理目录只读镜像"),
                    detail: TroveL10n.t("wizard.mount.feat2.desc", fallback: "基于 inode 与 8KB 前缀摘要追踪 Finder 移动与改名；自由多归类请使用侧栏「虚拟合集」。")
                )
                AISurfaceDivider()
                inPlaceFeatureRow(
                    icon: "hand.raised.fill",
                    title: TroveL10n.t("wizard.mount.feat3.title", fallback: "原位删改安全红线"),
                    detail: TroveL10n.t("wizard.mount.feat3.desc", fallback: "重命名默认仅改标题不动磁盘文件名；删除默认仅从索引隐藏，移至系统废纸篓需二次确认且绝不降级强删。")
                )
            }
        }
    }

    @ViewBuilder
    private func mountExistingLibraryGuidanceCard(kind: LibraryKind, path: String) -> some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                Image(systemName: kind.sfSymbol)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(kind == .eagleLegacy ? Color.orange : (kind == .inPlaceFolder ? Color.teal : Color.accentColor))
                VStack(alignment: .leading, spacing: 2) {
                    Text(
                        kind == .eagleLegacy
                            ? TroveL10n.t("wizard.mount.existing.eagle_title", fallback: "检测到 Eagle 资源库（.library）")
                            : (kind == .troveManaged
                                ? TroveL10n.t("wizard.mount.existing.trove_title", fallback: "检测到 Trove 原生库（.trovelib）")
                                : TroveL10n.t("wizard.mount.existing.inplace_title", fallback: "该目录已挂载为原位资源库"))
                    )
                    .font(.callout.weight(.semibold))
                    Text(
                        kind == .eagleLegacy
                            ? TroveL10n.t("wizard.mount.existing.eagle_desc", fallback: "建议直接无损迁移为 .trovelib 原生库（同卷 APFS 零占盘），或以兼容模式直接打开。")
                            : (kind == .troveManaged
                                ? TroveL10n.t("wizard.mount.existing.trove_desc", fallback: "原生资源库包无需原位挂载，可直接打开使用完整 SQLite 引擎。")
                                : TroveL10n.t("wizard.mount.existing.inplace_desc", fallback: "该目录已存在原位索引记录，可直接打开并保留既有标签与审片状态。"))
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }

            HStack(spacing: 8) {
                if kind == .eagleLegacy {
                    Button {
                        activeTab = .migrate
                        migrateStep = .selectSource
                        selectEagleSource(path: path)
                    } label: {
                        Label(TroveL10n.t("wizard.mount.existing.migrate_btn", fallback: "迁移为原生库（推荐）"), systemImage: "arrow.triangle.2.circlepath")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button(TroveL10n.t("wall.drop_eagle.compat_open", fallback: "兼容模式直接打开")) {
                        dismiss()
                        appState.openLibrary(path: path)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                } else {
                    Button(
                        kind == .troveManaged
                            ? TroveL10n.t("wizard.mount.existing.open_trove", fallback: "直接打开原生库")
                            : TroveL10n.t("wizard.mount.existing.open_inplace", fallback: "直接打开原位库")
                    ) {
                        dismiss()
                        appState.openLibrary(path: path)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                Spacer()
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(Color.accentColor.opacity(0.08), in: shape)
        .overlay(
            shape.strokeBorder(Color.accentColor.opacity(0.26), lineWidth: 0.8)
        )
    }

    private func mountInPlaceSuccessCard(_ result: InPlaceMountResult) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            AISurfaceCard(padded: false) {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 10) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 22))
                            .foregroundStyle(.teal)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(TroveL10n.t("wizard.mount.done.title", fallback: "原位挂载成功 · 首扫已完成"))
                                .font(.callout.weight(.semibold))
                            Text(result.path)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                                .truncationMode(.middle)
                                .textSelection(.enabled)
                        }
                        Spacer()
                        AIStatusBadge(
                            result.offlineReadOnly
                                ? TroveL10n.t("wizard.mount.done.badge_ro", fallback: "只读预览")
                                : TroveL10n.t("wizard.mount.done.badge_watch", fallback: "实时监听就绪"),
                            style: result.offlineReadOnly ? .warning : .active
                        )
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)

                    AISurfaceDivider()

                    HStack(spacing: 16) {
                        preflightMetric(label: TroveL10n.t("wizard.mount.done.m_assets", fallback: "首扫素材"), value: TroveFormat.count(result.itemCount))
                        preflightMetric(label: TroveL10n.t("wizard.mount.done.m_folders", fallback: "物理目录"), value: TroveFormat.count(result.folderCount))
                        preflightMetric(label: TroveL10n.t("wizard.mount.done.m_elapsed", fallback: "首扫耗时"), value: String(format: "%.0f ms", result.elapsedMs))
                        Spacer()
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                }
            }

            HStack(spacing: 6) {
                Image(systemName: "checkmark.shield.fill")
                    .font(.caption)
                    .foregroundStyle(.teal)
                Text(TroveL10n.t("wizard.mount.done.footer", fallback: "原目录内 0 个新增私有文件；数据库与衍生索引已独立保存于 Application Support。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 2)
        }
    }

    private func selectInPlaceMountFolder(path: String) {
        let stdPath = URL(fileURLWithPath: path).standardizedFileURL.path
        mountSelectedPath = stdPath
        libraryOps.resetMountInPlaceFeedbackIfIdle()
        let validation = AppState.validateInPlaceMountPath(stdPath)
        mountValidation = validation
        mountVolumeProbe = NetworkVolumeBookmarkStore.probeVolume(
            at: URL(fileURLWithPath: stdPath, isDirectory: true)
        )
        if case .valid(let normPath) = validation {
            mountSelectedPath = normPath
            mountDisplayName = URL(fileURLWithPath: normPath).lastPathComponent
        }
    }

    private func submitMountInPlaceFolder() {
        guard let normPath = validMountNormalizedPath, !isMountingInPlace else { return }
        let trimmedName = mountDisplayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let globs = effectiveMountIgnoreGlobs
        NetworkVolumeCoordinator.shared.setPendingMountNetProfile(mountNetProfile, forPath: normPath)
        libraryOps.startMountInPlaceFolder(
            path: normPath,
            name: trimmedName.isEmpty ? nil : trimmedName,
            ignoreGlobs: globs,
            appState: appState
        )
    }

    private nonisolated static func friendlyIgnoreGlobLabel(_ pattern: String) -> String {
        switch pattern {
        case ".*":
            return TroveL10n.t("wizard.mount.ignore_hidden", fallback: ".*（隐藏文件）")
        default:
            return pattern
        }
    }

    private func inPlaceFeatureRow(icon: String, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(.teal)
                .frame(width: 20)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.callout.weight(.medium))
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    // MARK: - Nonisolated Filesystem & Volume Probing Helpers

    private nonisolated static func defaultPicturesDirectory() -> URL {
        FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).appendingPathComponent("Pictures", isDirectory: true)
    }

    private nonisolated static func containsIllegalFilenameChars(_ raw: String) -> Bool {
        for ch in raw {
            if ch == "/" || ch == ":" || ch == "\0" || ch.isNewline {
                return true
            }
        }
        return false
    }

    private nonisolated static func normalizeLibraryStem(_ raw: String, strippingExtension ext: String) -> String {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let suffix = ".\(ext.lowercased())"
        if trimmed.lowercased().hasSuffix(suffix) {
            trimmed = String(trimmed.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return trimmed
    }

    private nonisolated static func suggestNonConflictingName(base: String, in dir: URL, ext: String) -> String {
        let fm = FileManager.default
        if !fm.fileExists(atPath: dir.appendingPathComponent("\(base).\(ext)").path) {
            return base
        }
        for i in 2...99 {
            let cand = "\(base) \(i)"
            if !fm.fileExists(atPath: dir.appendingPathComponent("\(cand).\(ext)").path) {
                return cand
            }
        }
        return base
    }

    private nonisolated static func abbreviatedPath(_ path: String) -> String {
        TroveViewFormatters.abbreviatedPath(path)
    }

    private nonisolated static func existingAncestorDirectory(of url: URL) -> URL {
        let fm = FileManager.default
        var cur = url.standardizedFileURL
        while cur.path != "/" {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: cur.path, isDirectory: &isDir), isDir.boolValue {
                return cur
            }
            cur = cur.deletingLastPathComponent()
        }
        return URL(fileURLWithPath: "/", isDirectory: true)
    }

    private nonisolated static func detectVolumeCloneCompatibility(
        sourceURL: URL,
        destinationParentURL: URL
    ) -> VolumeCloneProbe {
        let keys: Set<URLResourceKey> = [.volumeIdentifierKey, .volumeSupportsFileCloningKey, .volumeNameKey]
        let dstDir = existingAncestorDirectory(of: destinationParentURL)
        let srcVals = try? sourceURL.standardizedFileURL.resourceValues(forKeys: keys)
        let dstVals = try? dstDir.resourceValues(forKeys: keys)

        let sameVolume: Bool = {
            guard let a = srcVals?.volumeIdentifier as? NSObject,
                  let b = dstVals?.volumeIdentifier as? NSObject
            else { return false }
            return a.isEqual(b)
        }()
        let supportsCloning = (srcVals?.volumeSupportsFileCloning == true) && (dstVals?.volumeSupportsFileCloning == true)
        return VolumeCloneProbe(
            sameVolume: sameVolume,
            supportsCloning: supportsCloning,
            sourceVolumeName: srcVals?.volumeName,
            destinationVolumeName: dstVals?.volumeName
        )
    }

    // Recognize the source without enumerating images. Statistics never block destination setup.
    nonisolated static func isEagleSource(_ url: URL) -> Bool {
        let fm = FileManager.default
        var directory: ObjCBool = false
        return fm.fileExists(atPath: url.appendingPathComponent("metadata.json").path, isDirectory: &directory)
            && !directory.boolValue
            && fm.fileExists(atPath: url.appendingPathComponent("images").path, isDirectory: &directory)
            && directory.boolValue
            && !(fm.fileExists(atPath: url.appendingPathComponent("manifest.json").path)
                && fm.fileExists(atPath: url.appendingPathComponent("catalog.sqlite").path))
    }

    private nonisolated static func eagleStatistics(path: String, stateDir: String) -> EaglePreflightInfo {
        let url = URL(fileURLWithPath: path, isDirectory: true)
        let fm = FileManager.default
        let metaURL = url.appendingPathComponent("metadata.json")
        let probe = TroveLibraryHandle.probeLibrary(path: path, stateDir: stateDir)
        var smartFolderCount = 0
        var tagCount = probe?.tagCount ?? 0

        func readBoundedJSONObject(_ fileURL: URL, maxBytes: Int64 = 64 * 1024 * 1024) -> [String: Any]? {
            guard !ICloudPlatformService.isDataless(path: fileURL.path),
                  let attrs = try? fm.attributesOfItem(atPath: fileURL.path),
                  let sz = attrs[.size] as? NSNumber,
                  sz.int64Value > 0, sz.int64Value <= maxBytes,
                  let data = try? Data(contentsOf: fileURL),
                  let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            else { return nil }
            return obj
        }

        if let obj = readBoundedJSONObject(metaURL) {
            if let smarts = obj["smartFolders"] as? [[String: Any]] {
                smartFolderCount = countFoldersRecursive(smarts)
            }
            if tagCount == 0, let groups = obj["tagsGroups"] as? [[String: Any]] {
                var uniq = Set<String>()
                for g in groups {
                    if let ts = g["tags"] as? [String] {
                        for t in ts { uniq.insert(t.lowercased()) }
                    }
                }
                tagCount = uniq.count
            }
        }

        let itemCount = probe?.itemCount ?? readBoundedJSONObject(url.appendingPathComponent("mtime.json"))?
            .keys.filter { $0 != "all" }.count ?? 0
        var extraKeys: [String] = []
        if let pid = probe?.libraryId, !pid.isEmpty {
            extraKeys.append(pid)
        }
        let caches = TrovePaths.detectDerivedCaches(for: url, extraCandidateKeys: extraKeys)
        return EaglePreflightInfo(
            sourcePath: path,
            name: probe?.name ?? url.deletingPathExtension().lastPathComponent,
            itemCount: itemCount,
            folderCount: probe?.folderCount ?? 0,
            tagCount: tagCount,
            smartFolderCount: smartFolderCount,
            caches: caches
        )
    }

    private nonisolated static func countFoldersRecursive(_ nodes: [[String: Any]]) -> Int {
        var total = 0
        for node in nodes {
            total += 1
            if let children = node["children"] as? [[String: Any]], !children.isEmpty {
                total += countFoldersRecursive(children)
            }
        }
        return total
    }

    // MARK: - AppKit Panels

    @MainActor
    private static func chooseDirectoryPanel(message: String, initialDir: URL) -> URL? {
        TroveFilePanel.chooseDirectory(
            message: message,
            prompt: TroveL10n.t("wizard.panel.choose", fallback: "选择"),
            initialDirectory: existingAncestorDirectory(of: initialDir)
        )
    }

    @MainActor
    private static func chooseEagleLibraryPanel() -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.treatsFilePackagesAsDirectories = false
        var types: [UTType] = [.folder, .package]
        if let eagleType = UTType(filenameExtension: "library") {
            types.insert(eagleType, at: 0)
        }
        panel.allowedContentTypes = types
        panel.message = TroveL10n.t("wizard.panel.eagle_msg", fallback: "选择要迁移的 Eagle .library 资源库")
        panel.prompt = TroveL10n.t("wizard.panel.choose_source", fallback: "选择源库")
        return panel.runModal() == .OK ? panel.url : nil
    }

    @MainActor
    private static func chooseImportSourcesPanel() -> [URL]? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.treatsFilePackagesAsDirectories = false
        panel.message = TroveL10n.t("wizard.panel.import_msg", fallback: "选择创建后立即导入的文件或文件夹")
        panel.prompt = TroveL10n.t("wizard.panel.choose", fallback: "选择")
        return (panel.runModal() == .OK && !panel.urls.isEmpty) ? panel.urls : nil
    }

    @MainActor
    private static func chooseInPlaceFolderPanel(initialDir: URL) -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.canCreateDirectories = false
        panel.allowsMultipleSelection = false
        panel.treatsFilePackagesAsDirectories = false
        var allowed: [UTType] = [.folder]
        if let troveType = UTType("com.trove.library")
            ?? UTType(filenameExtension: "trovelib", conformingTo: .package)
            ?? UTType(filenameExtension: "trovelib")
        {
            allowed.append(troveType)
        }
        if let eagleType = UTType("com.trove.eagle-library")
            ?? UTType(filenameExtension: "library", conformingTo: .package)
            ?? UTType(filenameExtension: "library")
        {
            allowed.append(eagleType)
        }
        panel.allowedContentTypes = allowed
        panel.directoryURL = existingAncestorDirectory(of: initialDir)
        panel.message = TroveL10n.t("wizard.panel.mount_msg", fallback: "选择要原位挂载的本地文件夹（不复制原文件，选到 .trovelib / .library 会自动引导）")
        panel.prompt = TroveL10n.t("wizard.panel.choose_folder", fallback: "选择目录")
        return panel.runModal() == .OK ? panel.url : nil
    }
}

// MARK: - In-Place Safe Delete Confirmation Sheet

struct InPlaceDeleteConfirmSheet: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var sheetRouter: SheetRouterStore
    @ObservedObject private var netVol = NetworkVolumeCoordinator.shared
    @ViewState private var dontAskAgain: Bool = false

    init(appState: AppState) {
        self.appState = appState
        self._sheetRouter = ObservedObject(wrappedValue: appState.sheetRouter)
    }

    private var items: [InPlaceDeleteItem] {
        appState.pendingInPlaceDeleteItems
    }

    private var isNetworkVolumeTarget: Bool {
        _ = netVol.revision
        return appState.isActiveLibraryOrTargetsOnNetworkVolume(items)
    }

    private var previewItems: ArraySlice<InPlaceDeleteItem> {
        items.prefix(5)
    }

    private var remainingCount: Int {
        max(0, items.count - 5)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "hand.raised.circle.fill")
                    .font(.system(size: 28))
                    .foregroundStyle(.teal)
                    .symbolRenderingMode(.hierarchical)

                VStack(alignment: .leading, spacing: 2) {
                    Text(
                        items.count == 1
                            ? TroveL10n.f("inplace.del.title_one", fallback: "移除原位素材「%@」", items[0].name)
                            : TroveL10n.f("inplace.del.title_many", fallback: "移除选中的 %d 项原位素材", items.count)
                    )
                        .font(.headline)
                        .lineLimit(1)
                    Text(TroveL10n.t("inplace.del.subtitle", fallback: "原位模式保护磁盘原文件，请选择仅隐藏或移至 macOS 系统废纸篓"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 15)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    // Option 1: Primary safe hide
                    AISurfaceCard(padded: false) {
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: "eye.slash.fill")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(.teal)
                                .frame(width: 22)
                                .padding(.top, 2)
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Text(TroveL10n.t("inplace.del.hide_title", fallback: "仅从 Trove 索引隐藏"))
                                        .font(.callout.weight(.semibold))
                                    AIStatusBadge(TroveL10n.t("inplace.del.hide_badge", fallback: "默认 · 安全"), style: .active)
                                }
                                Text(TroveL10n.t("inplace.del.hide_desc", fallback: "不碰磁盘原始文件，重扫目录也不会复现；可随时在侧栏「已隐藏」恢复或按 ⌘Z 撤销。"))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 11)
                    }
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(Color.teal.opacity(0.32), lineWidth: 1)
                    )

                    // Option 2: Secondary destructive system trash (strictly disabled for read-only Apple Photos!)
                    if appState.isApplePhotosLibrary {
                        AISurfaceCard(padded: false) {
                            HStack(alignment: .top, spacing: 10) {
                                Image(systemName: "lock.shield.fill")
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 22)
                                    .padding(.top, 2)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(TroveL10n.t("apple_photos.del.readonly_title", fallback: "系统「照片」原库受严格只读保护"))
                                        .font(.callout.weight(.semibold))
                                    Text(TroveL10n.t("apple_photos.del.readonly_desc", fallback: "Trove 不会修改或删除 macOS「照片」及 iCloud 照片中的任何文件；若需彻底删除，请在系统「照片」App 中操作。"))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                        }
                    } else {
                        if isNetworkVolumeTarget {
                            AIWarningBanner(
                                TroveL10n.t(
                                    "inplace.del.network_trash_warning",
                                    fallback: "当前素材位于网络卷（SMB/NFS/NAS）：网络共享卷通常不支持 macOS 系统废纸篓。若移至废纸篓失败，Trove 将立即中止并保留原文件，绝不会降级执行永久删除。建议优先使用「仅从 Trove 索引隐藏」。"
                                )
                            )
                        }
                        AISurfaceCard(padded: false) {
                            VStack(alignment: .leading, spacing: 0) {
                                HStack(alignment: .top, spacing: 10) {
                                    Image(systemName: "trash.fill")
                                        .font(.system(size: 14, weight: .semibold))
                                        .foregroundStyle(.red)
                                        .frame(width: 22)
                                        .padding(.top, 2)
                                    VStack(alignment: .leading, spacing: 3) {
                                        HStack(spacing: 6) {
                                            Text(TroveL10n.t("inplace.del.trash_title", fallback: "移至 macOS 系统废纸篓"))
                                                .font(.callout.weight(.semibold))
                                                .foregroundStyle(.red)
                                            Text(TroveL10n.f("inplace.del.file_count", fallback: "共 %d 个文件", items.count))
                                                .font(.caption2.monospacedDigit())
                                                .foregroundStyle(.secondary)
                                        }
                                        Text(TroveL10n.t("inplace.del.trash_desc", fallback: "将真实磁盘文件移入系统废纸篓（支持在 Finder 废纸篓放回）。若网络卷或只读卷不支持废纸篓将直接报错中止，绝不降级强制删除。"))
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                }
                                .padding(.horizontal, 14)
                                .padding(.vertical, 10)

                                if !previewItems.isEmpty {
                                    AISurfaceDivider()

                                    VStack(alignment: .leading, spacing: 5) {
                                        ForEach(previewItems) { item in
                                            HStack(spacing: 6) {
                                                Image(systemName: "doc")
                                                    .font(.system(size: 10))
                                                    .foregroundStyle(.tertiary)
                                                Text(item.diskPath ?? item.name)
                                                    .font(.caption2.monospaced())
                                                    .foregroundStyle(.secondary)
                                                    .lineLimit(1)
                                                    .truncationMode(.middle)
                                                    .textSelection(.enabled)
                                            }
                                        }
                                        if remainingCount > 0 {
                                            Text(TroveL10n.f("inplace.del.more_files", fallback: "… 以及其余 %d 个文件（共 %d 项）", remainingCount, items.count))
                                                .font(.caption2)
                                                .foregroundStyle(.tertiary)
                                                .padding(.top, 2)
                                        }
                                    }
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 9)
                                }
                            }
                        }
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(Color.red.opacity(0.24), lineWidth: 0.8)
                        )
                    }

                    if let errMsg = appState.inPlaceDeleteErrorMessage, !errMsg.isEmpty {
                        AIWarningBanner(errMsg)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 14)
            }
            .frame(maxHeight: 330)

            if !appState.skipInPlaceHideConfirm {
                HStack(spacing: 8) {
                    Toggle(isOn: $dontAskAgain) {
                        Text(
                            appState.isApplePhotosLibrary
                                ? TroveL10n.t("inplace.del.dont_ask_photos", fallback: "不再提示，以后直接从 Trove 隐藏（可在「设置 → 通用」重新开启）")
                                : TroveL10n.t("inplace.del.dont_ask_hide", fallback: "不再提示，以后默认仅从 Trove 索引隐藏（可在「设置 → 通用」重新开启）")
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    .toggleStyle(.checkbox)
                    .disabled(appState.isPerformingInPlaceSystemTrash)
                    Spacer()
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 12)
            }

            Divider()

            HStack(spacing: 10) {
                if !appState.isApplePhotosLibrary {
                    Button(role: .destructive) {
                        appState.trashInPlaceSelectedItemsToSystemTrash()
                    } label: {
                        HStack(spacing: 5) {
                            if appState.isPerformingInPlaceSystemTrash {
                                ProgressView()
                                    .controlSize(.mini)
                            } else {
                                Image(systemName: "trash")
                            }
                            Text(
                                appState.isPerformingInPlaceSystemTrash
                                    ? TroveL10n.t("inplace.del.trashing", fallback: "正在移至废纸篓…")
                                    : TroveL10n.t("inplace.del.trash_title", fallback: "移至 macOS 系统废纸篓")
                            )
                        }
                    }
                    .buttonStyle(.bordered)
                    .tint(.red)
                    .disabled(appState.isPerformingInPlaceSystemTrash || items.isEmpty)
                }

                Spacer()

                Button(
                    appState.isPerformingInPlaceSystemTrash
                        ? TroveL10n.t("action.run_in_background", fallback: "后台继续")
                        : TroveL10n.t("common.cancel", fallback: "取消")
                ) {
                    appState.cancelPendingInPlaceDelete()
                }
                .keyboardShortcut(.cancelAction)

                Button {
                    appState.hideInPlaceSelectedItems(rememberSkipConfirm: dontAskAgain)
                } label: {
                    Label(TroveL10n.t("inplace.del.hide_title", fallback: "仅从 Trove 索引隐藏"), systemImage: "eye.slash")
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(appState.isPerformingInPlaceSystemTrash || items.isEmpty)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .frame(width: 540)
    }
}

// MARK: - In-Place Paste / Collect Destination Picker Sheet (Q2)

struct InPlaceIngestDestinationSheet: View {
    let appState: AppState
    let request: PendingInPlaceIngestDestination

    private enum PickMode: String, CaseIterable, Identifiable {
        case existingFolder
        case createSubdir
        case customDirectory

        var id: String { rawValue }
    }

    @ViewState private var pickMode: PickMode = .existingFolder
    @ViewState private var selectedPhysicalFolderId: String? = nil
    @ViewState private var newSubdirDraft: String = ""
    @ViewState private var customDirectoryPath: String = ""
    @ViewState private var rememberForLibrary: Bool = true
    @ViewState private var didInitialize: Bool = false

    private var cleanNewSubdirName: String {
        newSubdirDraft.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var validationError: String? {
        switch pickMode {
        case .existingFolder:
            guard let fid = selectedPhysicalFolderId,
                  request.availablePhysicalFolders.contains(where: { $0.id == fid })
            else {
                return TroveL10n.t("inplace.dest.err.pick_subdir", fallback: "请选择一个物理子目录")
            }
            return nil
        case .createSubdir:
            if cleanNewSubdirName.isEmpty {
                return TroveL10n.t("inplace.dest.err.empty_subdir", fallback: "请输入新子目录名称")
            }
            if cleanNewSubdirName.contains("/") || cleanNewSubdirName.contains(":") || cleanNewSubdirName == "." || cleanNewSubdirName == ".." {
                return TroveL10n.t("inplace.dest.err.illegal_subdir", fallback: "子目录名称不能包含路径分隔符（/）或冒号（:）")
            }
            if cleanNewSubdirName.hasPrefix(".") {
                return TroveL10n.t("inplace.dest.err.dot_subdir", fallback: "子目录名称不能以点号（.）开头")
            }
            return nil
        case .customDirectory:
            if customDirectoryPath.isEmpty {
                return TroveL10n.t("inplace.dest.err.pick_dir", fallback: "请选择本地存放目录")
            }
            let rootStd = URL(fileURLWithPath: request.rootPath).standardizedFileURL.path
            let dstStd = URL(fileURLWithPath: customDirectoryPath).standardizedFileURL.path
            if dstStd != rootStd && !dstStd.hasPrefix(rootStd + "/") {
                return TroveL10n.t("inplace.dest.err.outside_root", fallback: "所选目录必须位于当前原位根目录之内")
            }
            return nil
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "folder.badge.plus")
                    .font(.system(size: 24))
                    .foregroundStyle(.teal)
                    .symbolRenderingMode(.hierarchical)
                VStack(alignment: .leading, spacing: 2) {
                    Text(TroveL10n.t("inplace.dest.title", fallback: "选择原位素材落盘位置"))
                        .font(.headline)
                    Text(
                        request.reason.isEmpty
                            ? TroveL10n.t("inplace.dest.default_reason", fallback: "当前位于根目录或虚拟合集，请指定粘贴/采集新文件的落盘子目录")
                            : request.reason
                    )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Spacer()
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(TroveL10n.t("inplace.dest.policy_note", fallback: "原位模式绝不静默新建目录。后续浏览物理子目录时新素材将直落该子目录；在根目录或虚拟合集时使用您授权的落盘位置。"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    Picker(TroveL10n.t("inplace.dest.mode_picker", fallback: "落盘方式"), selection: $pickMode) {
                        if !request.availablePhysicalFolders.isEmpty {
                            Text(TroveL10n.t("inplace.dest.mode.existing", fallback: "已有子目录")).tag(PickMode.existingFolder)
                        }
                        Text(TroveL10n.t("inplace.dest.mode.create", fallback: "新建收件子目录")).tag(PickMode.createSubdir)
                        Text(TroveL10n.t("inplace.dest.mode.custom", fallback: "指定根目录内路径")).tag(PickMode.customDirectory)
                    }
                    .pickerStyle(.segmented)

                    switch pickMode {
                    case .existingFolder:
                        AISurfaceCard(padded: false) {
                            ScrollView {
                                LazyVStack(alignment: .leading, spacing: 2) {
                                    ForEach(request.availablePhysicalFolders) { folder in
                                        let isSel = selectedPhysicalFolderId == folder.id
                                        let indent = CGFloat(min(max(0, folder.depth), 5)) * 12.0
                                        Button {
                                            selectedPhysicalFolderId = folder.id
                                        } label: {
                                            HStack(spacing: 7) {
                                                Image(systemName: isSel ? "checkmark.circle.fill" : "folder")
                                                    .font(.caption)
                                                    .foregroundStyle(isSel ? Color.teal : Color.secondary)
                                                    .frame(width: 14)
                                                VStack(alignment: .leading, spacing: 1) {
                                                    Text(folder.name)
                                                        .font(.callout)
                                                        .foregroundStyle(.primary)
                                                        .lineLimit(1)
                                                    if let rel = folder.fsRelDir, !rel.isEmpty {
                                                        Text(rel)
                                                            .font(.caption2.monospaced())
                                                            .foregroundStyle(.tertiary)
                                                            .lineLimit(1)
                                                    }
                                                }
                                                Spacer()
                                                Text("\(folder.count)")
                                                    .font(.caption2.monospacedDigit())
                                                    .foregroundStyle(.secondary)
                                            }
                                            .padding(.leading, 10 + indent)
                                            .padding(.trailing, 10)
                                            .padding(.vertical, 6)
                                            .background(
                                                isSel ? Color.teal.opacity(0.14) : Color.clear,
                                                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                                            )
                                            .contentShape(Rectangle())
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                                .padding(6)
                            }
                            .frame(maxHeight: 165)
                        }

                    case .createSubdir:
                        AISurfaceCard {
                            VStack(alignment: .leading, spacing: 8) {
                                Text(TroveL10n.t("inplace.dest.create_label", fallback: "授权在原位根目录下创建收件子目录"))
                                    .font(.callout.weight(.medium))
                                TextField(TroveL10n.f("inplace.dest.create_ph", fallback: "例如：%@", request.suggestedSubdirName), text: $newSubdirDraft)
                                    .textFieldStyle(.roundedBorder)
                                let previewPath = URL(fileURLWithPath: request.rootPath, isDirectory: true)
                                    .appendingPathComponent(cleanNewSubdirName.isEmpty ? request.suggestedSubdirName : cleanNewSubdirName)
                                    .path
                                Text(previewPath)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                                    .truncationMode(.middle)
                            }
                        }

                    case .customDirectory:
                        AISurfaceCard {
                            HStack(spacing: 10) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(TroveL10n.t("inplace.dest.custom_label", fallback: "落盘目录（需在原位根目录内）"))
                                        .font(.callout.weight(.medium))
                                    Text(customDirectoryPath.isEmpty ? request.rootPath : customDirectoryPath)
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                        .truncationMode(.middle)
                                }
                                Spacer()
                                Button(TroveL10n.t("inplace.dest.choose_btn", fallback: "选择…")) {
                                    let panel = NSOpenPanel()
                                    panel.canChooseDirectories = true
                                    panel.canChooseFiles = false
                                    panel.canCreateDirectories = true
                                    panel.allowsMultipleSelection = false
                                    panel.directoryURL = URL(fileURLWithPath: customDirectoryPath.isEmpty ? request.rootPath : customDirectoryPath, isDirectory: true)
                                    panel.message = TroveL10n.t("inplace.dest.panel_msg", fallback: "选择位于原位根目录内的素材落盘目录")
                                    panel.prompt = TroveL10n.t("wizard.panel.choose", fallback: "选择")
                                    if panel.runModal() == .OK, let u = panel.url {
                                        customDirectoryPath = u.standardizedFileURL.path
                                    }
                                }
                                .controlSize(.small)
                            }
                        }
                    }

                    if let err = validationError {
                        AIWarningBanner(err)
                    }

                    Toggle(isOn: $rememberForLibrary) {
                        Text(TroveL10n.t("inplace.dest.remember", fallback: "为此原位库记住该落盘目录（下次粘贴或采集直接生效）"))
                            .font(.caption)
                    }
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 14)
            }
            .frame(maxHeight: 330)

            Divider()

            HStack {
                Spacer()
                Button(TroveL10n.t("common.cancel", fallback: "取消")) {
                    appState.cancelPendingInPlaceIngestDestination()
                }
                .keyboardShortcut(.cancelAction)

                Button(TroveL10n.t("inplace.dest.confirm", fallback: "确认落盘目录")) {
                    commitSelection()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(validationError != nil)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .frame(width: 500)
        .onAppear {
            guard !didInitialize else { return }
            didInitialize = true
            newSubdirDraft = request.suggestedSubdirName.isEmpty ? "Trove Inbox" : request.suggestedSubdirName
            customDirectoryPath = request.rootPath
            if let first = request.availablePhysicalFolders.first {
                pickMode = .existingFolder
                selectedPhysicalFolderId = first.id
            } else {
                pickMode = .createSubdir
            }
        }
    }

    private func commitSelection() {
        switch pickMode {
        case .existingFolder:
            guard let fid = selectedPhysicalFolderId,
                  let folder = request.availablePhysicalFolders.first(where: { $0.id == fid })
            else { return }
            let targetPath: String = {
                if let url = appState.physicalFolderDiskURL(for: fid) {
                    return url.path
                }
                if let rel = folder.fsRelDir, !rel.isEmpty {
                    return URL(fileURLWithPath: request.rootPath, isDirectory: true)
                        .appendingPathComponent(rel, isDirectory: true).path
                }
                return URL(fileURLWithPath: request.rootPath, isDirectory: true)
                    .appendingPathComponent(folder.name, isDirectory: true).path
            }()
            appState.confirmInPlaceIngestDestination(directoryPath: targetPath, rememberForLibrary: rememberForLibrary)

        case .createSubdir:
            guard !cleanNewSubdirName.isEmpty else { return }
            appState.confirmInPlaceIngestCreateSubdir(name: cleanNewSubdirName, rememberForLibrary: rememberForLibrary)

        case .customDirectory:
            let path = customDirectoryPath.isEmpty ? request.rootPath : customDirectoryPath
            appState.confirmInPlaceIngestDestination(directoryPath: path, rememberForLibrary: rememberForLibrary)
        }
    }
}
