import AppKit
import Combine
import CTroveFFI
import Foundation
import Metal
import SwiftUI

@MainActor
final class InspectorState: ObservableObject {
    @Published var isPresented: Bool = false
    @Published var selectedItemIdx: UInt32?
    @Published var selectedDetail: [String: Any]?
    @Published var selectedOriginalPath: String?
    @Published var selectedImage: NSImage?
    @Published var newTagText: String = ""
    @Published var annotationDraft: String = ""
    @Published var urlDraft: String = ""
    var previewLoadedForItemIdx: UInt32?
}

struct LibraryCanvasError: Equatable, Identifiable, Sendable {
    enum Kind: Equatable, Sendable {
        case openLibraryFailed
        case reloadLibraryFailed
    }

    let id: UUID
    let kind: Kind
    let libraryPath: String
    let libraryName: String
    let message: String
    let timestamp: Date

    init(
        id: UUID = UUID(),
        kind: Kind,
        libraryPath: String,
        libraryName: String,
        message: String,
        timestamp: Date = Date()
    ) {
        self.id = id
        self.kind = kind
        self.libraryPath = libraryPath
        self.libraryName = libraryName
        self.message = message
        self.timestamp = timestamp
    }
}

/// Decoupled selection state so high-frequency clicks, Shift/Cmd range selection, and arrow
/// scrubbing only invalidate selection-aware leaves (Inspector, Batch HUD, selection menus)
/// instead of triggering monolithic `AppState` / `ContentView` / `SidebarView` rebuild storms.
@MainActor
final class SelectionState: ObservableObject {
    @Published var selectedItemIndices: Set<UInt32> = []
    @Published var primarySelectedIndex: UInt32? = nil
    var selectionVersion: UInt64 = 0
}

@MainActor
final class WallHudState: ObservableObject {
    @Published var selectedCount: Int = 0
    @Published var hasSelection: Bool = false
    @Published var hasBatchSelection: Bool = false
    @Published var primarySelectionStar: Int = 0
    @Published var primarySelectionTriage: Int = 0
    /// Non-nil when all selected items share the same star rating (0...5); nil indicates mixed multi-select.
    @Published var unanimousSelectionStar: Int? = nil
    /// Non-nil when all selected items share the same triage flag (-1/0/1); nil indicates mixed multi-select.
    @Published var unanimousSelectionTriage: Int? = nil
    @Published var layoutCols: Int = 1
    @Published var layoutRevision: UInt64 = 0
    @Published var viewportWidth: Float = 960.0
    @Published var liveZoomCols: Int? = nil
    @Published var liveZoomNorm: Double? = nil
}

struct ScopeBreadcrumbItem: Identifiable, Equatable {
    let id: String
    let title: String
    let sfSymbol: String
    let targetScope: SidebarScope
    let isCurrent: Bool
}

/// Coalesced value snapshot for library summary metadata so `applySummaryDict` emits a single
/// `objectWillChange` pulse instead of 25+ individual `@Published` notifications, and caches
/// derived privacy/tag/folder lookups in O(1) for Sidebar & Inspector.
struct LibrarySummarySnapshot: Equatable {
    var libraryName: String = "Trove"
    var libraryKind: LibraryKind = .troveManaged
    var sourceProvider: String? = nil
    var storageWritable: Bool = true
    var canUndo: Bool = false
    var canRedo: Bool = false
    var undoLabel: String = ""
    var redoLabel: String = ""
    var totalItems: Int = 0
    var aliveCount: Int = 0
    var aliveBytes: UInt64 = 0
    var inboxCount: Int = 0
    var unfiledCount: Int = 0
    var untaggedCount: Int = 0
    var missingCount: Int = 0
    var deletedCount: Int = 0
    var starCounts: [Int] = [0, 0, 0, 0, 0, 0]
    var folderTree: [FolderTreeNode] = []
    var flatFolders: [FlatFolderItem] = []
    var folderPrivacy: [String: FolderPrivacyState] = [:]
    var isInPlaceOfflineReadOnly: Bool = false
    var syncSafeMode: Bool = false
    var hasSyncConflict: Bool = false
    var syncConflictFiles: [String] = []
    var isCloudSyncedPath: Bool = false
    var isICloudLibrary: Bool = false
    var cloudStorageKind: CloudStorageProviderKind = .local
    var cloudCapabilities: CloudProviderCapabilities = []
    var cloudProviderName: String = "Local"

    var isFileProviderCloudLibrary: Bool { cloudStorageKind.isFileProvider }
    var supportsCloudHydration: Bool { cloudCapabilities.contains(.datalessHydration) }
    var supportsCloudEviction: Bool { cloudCapabilities.contains(.eviction) }
    var supportsCloudSoftLease: Bool { libraryKind == .troveManaged && cloudCapabilities.contains(.softLease) }
    var supportsCloudFilePresenter: Bool { libraryKind == .troveManaged && cloudCapabilities.contains(.filePresenter) }
    var supportsCloudLightweightPreviews: Bool { libraryKind == .troveManaged && cloudCapabilities.contains(.lightweightPreviews) }
    var supportsNSFileVersionConflicts: Bool { cloudCapabilities.contains(.nsFileVersionConflicts) }
    var lastWriterHostName: String? = nil
    var lastWriterTimestampMs: Int64? = nil
    var xmpMode: XmpSidecarMode = .off
    var smartFolders: [SmartFolderItem] = []
    var tags: [SidebarTag] = []
    var tagGroups: [TagGroupItem] = []
    var exts: [SidebarExt] = []
    var formatCounts: [FormatStat] = []
    var domainCounts: [DomainStat] = []

    // Precomputed O(1) derived caches rebuilt alongside summary updates
    var effectiveFolderPrivacyById: [String: FolderPrivacyState] = [:]
    var restrictedAIFolderIds: Set<String> = []
    var restrictedMCPFolderIds: Set<String> = []
    var tagCountByLower: [String: Int] = [:]
    var writableFolders: [FlatFolderItem] = []
    var folderById: [String: FlatFolderItem] = [:]
    var folderParentById: [String: String] = [:]

    mutating func rebuildDerivedCaches() {
        var effMap: [String: FolderPrivacyState] = [:]
        effMap.reserveCapacity(max(flatFolders.count, folderPrivacy.count))
        var aiBlocked = Set<String>()
        var mcpBlocked = Set<String>()
        var parentMap: [String: String] = [:]
        parentMap.reserveCapacity(flatFolders.count)

        func walkPrivacy(
            _ nodes: [FolderTreeNode],
            parentId: String?,
            parentAI: Bool,
            parentMCP: Bool,
            parentCloud: Bool
        ) {
            for node in nodes {
                if let parentId {
                    parentMap[node.id] = parentId
                }
                let own = folderPrivacy[node.id] ?? .defaultAllowed
                let effAI = parentAI && own.aiIndexingAllowed
                let effMCP = parentMCP && own.mcpVisible
                let effCloud = parentCloud && own.cloudAiAllowed
                effMap[node.id] = FolderPrivacyState(
                    aiIndexingAllowed: effAI,
                    mcpVisible: effMCP,
                    cloudAiAllowed: effCloud
                )
                if !effAI { aiBlocked.insert(node.id) }
                if !effMCP { mcpBlocked.insert(node.id) }
                if !node.children.isEmpty {
                    walkPrivacy(
                        node.children,
                        parentId: node.id,
                        parentAI: effAI,
                        parentMCP: effMCP,
                        parentCloud: effCloud
                    )
                }
            }
        }
        walkPrivacy(folderTree, parentId: nil, parentAI: true, parentMCP: true, parentCloud: true)
        folderParentById = parentMap
        for (fid, st) in folderPrivacy {
            if effMap[fid] == nil {
                effMap[fid] = st
            }
            if !st.aiIndexingAllowed { aiBlocked.insert(fid) }
            if !st.mcpVisible { mcpBlocked.insert(fid) }
        }
        effectiveFolderPrivacyById = effMap
        restrictedAIFolderIds = aiBlocked
        restrictedMCPFolderIds = mcpBlocked

        var tMap: [String: Int] = [:]
        tMap.reserveCapacity(tags.count)
        for t in tags {
            tMap[t.name.lowercased()] = t.count
        }
        tagCountByLower = tMap

        if libraryKind == .inPlaceFolder {
            writableFolders = flatFolders.filter { !$0.isPhysicalFS }
        } else {
            writableFolders = flatFolders
        }

        var fMap: [String: FlatFolderItem] = [:]
        fMap.reserveCapacity(flatFolders.count)
        for f in flatFolders {
            fMap[f.id] = f
        }
        folderById = fMap
    }

    private static func smartFoldersEqual(_ lhs: [SmartFolderItem], _ rhs: [SmartFolderItem]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        for (a, b) in zip(lhs, rhs) {
            if a.id != b.id
                || a.name != b.name
                || a.icon != b.icon
                || a.iconColor != b.iconColor
                || a.count != b.count
                || a.conditionGroups != b.conditionGroups
            {
                return false
            }
        }
        return true
    }

    static func == (lhs: LibrarySummarySnapshot, rhs: LibrarySummarySnapshot) -> Bool {
        lhs.libraryName == rhs.libraryName
            && lhs.libraryKind == rhs.libraryKind
            && lhs.sourceProvider == rhs.sourceProvider
            && lhs.storageWritable == rhs.storageWritable
            && lhs.canUndo == rhs.canUndo
            && lhs.canRedo == rhs.canRedo
            && lhs.undoLabel == rhs.undoLabel
            && lhs.redoLabel == rhs.redoLabel
            && lhs.totalItems == rhs.totalItems
            && lhs.aliveCount == rhs.aliveCount
            && lhs.aliveBytes == rhs.aliveBytes
            && lhs.inboxCount == rhs.inboxCount
            && lhs.unfiledCount == rhs.unfiledCount
            && lhs.untaggedCount == rhs.untaggedCount
            && lhs.missingCount == rhs.missingCount
            && lhs.deletedCount == rhs.deletedCount
            && lhs.starCounts == rhs.starCounts
            && lhs.folderTree == rhs.folderTree
            && lhs.flatFolders == rhs.flatFolders
            && lhs.folderPrivacy == rhs.folderPrivacy
            && lhs.isInPlaceOfflineReadOnly == rhs.isInPlaceOfflineReadOnly
            && lhs.syncSafeMode == rhs.syncSafeMode
            && lhs.hasSyncConflict == rhs.hasSyncConflict
            && lhs.syncConflictFiles == rhs.syncConflictFiles
            && lhs.isCloudSyncedPath == rhs.isCloudSyncedPath
            && lhs.isICloudLibrary == rhs.isICloudLibrary
            && lhs.cloudStorageKind == rhs.cloudStorageKind
            && lhs.cloudCapabilities == rhs.cloudCapabilities
            && lhs.cloudProviderName == rhs.cloudProviderName
            && lhs.lastWriterHostName == rhs.lastWriterHostName
            && lhs.lastWriterTimestampMs == rhs.lastWriterTimestampMs
            && lhs.xmpMode == rhs.xmpMode
            && smartFoldersEqual(lhs.smartFolders, rhs.smartFolders)
            && lhs.tags == rhs.tags
            && lhs.tagGroups == rhs.tagGroups
            && lhs.exts == rhs.exts
            && lhs.formatCounts == rhs.formatCounts
            && lhs.domainCounts == rhs.domainCounts
    }
}

enum QuickJumpLaunchMode: String, Equatable, Sendable {
    case standard
    case quickFileFolder
    case quickTag
}

@MainActor
final class AppState: ObservableObject {
    enum AIStudioTab: String, CaseIterable, Identifiable, Hashable, Sendable {
        case overview
        case models
        case settings

        nonisolated var id: String { rawValue }

        nonisolated var label: String {
            switch self {
            case .overview: return TroveL10n.t("model.ai_tab.overview", fallback: "概览")
            case .models: return TroveL10n.t("model.ai_tab.models", fallback: "本地模型")
            case .settings: return TroveL10n.t("model.ai_tab.settings", fallback: "设置与存储")
            }
        }
    }

    #if TROVE_VERIFY
    var isLiveUITestMode: Bool = false
    #endif

    // MARK: - Window Session Identity (Multi-Window Parallelism)
    let windowSessionId: UUID
    let isPrimaryWindowSession: Bool

    // MARK: - Library Summary & Metadata

    /// Structured dynamic read-only reason covering cloud conflicts, iCloud hydration,
    /// multi-device soft leases, In-Place offline volumes, Eagle locks, and filesystem permissions.
    var activeReadOnlyReason: ReadOnlyReason? {
        if hasSyncConflict || !cloudConflictVersions.isEmpty {
            return .syncConflict
        }
        if isHydratingLibraryIndex {
            return .icloudIndexHydrating
        }
        if let peer = cloudSoftLeasePeer {
            return .icloudSoftLease(hostName: peer.hostName)
        }
        if let netReason = networkVolumeReadOnlyReason {
            return netReason
        }
        if isInPlaceOfflineReadOnly {
            return .inPlaceOffline
        }
        if !summary.storageWritable {
            if libraryKind == .eagleLegacy {
                return .eagleLocked
            }
            return .permissionDenied
        }
        return nil
    }

    /// Dynamic read-only explanation distinguishing Cloud Sync Conflict, iCloud index hydration,
    /// multi-device soft lease contention, In-Place offline volume, Eagle lock, and permissions.
    var readOnlyReasonMessage: String {
        if let reason = activeReadOnlyReason {
            return reason.localizedMessage
        }
        if libraryKind == .eagleLegacy {
            return ReadOnlyReason.eagleLocked.localizedMessage
        }
        return ReadOnlyReason.permissionDenied.localizedMessage
    }

    var readOnlyBannerShortTitle: String {
        if let reason = activeReadOnlyReason {
            return reason.shortBannerTitle
        }
        return TroveL10n.t("readonly.generic", fallback: "资源库当前为只读模式")
    }

    @Published var summary = LibrarySummarySnapshot()
    @Published var libraryPath: String = "" {
        didSet {
            if oldValue != libraryPath {
                peopleBrowseState = PeopleBrowseState()
                peopleWorkspace.reset()
                showDSLAssistPopover = false
                activeWorkspacePresetId = nil
                loadRecentSearchesForCurrentLibrary()
                loadWorkspacePresetsForCurrentLibrary()
            }
        }
    }
    @Published var isLoadingLibrary: Bool = false
    @Published var canvasError: LibraryCanvasError? = nil
    @Published var isReconcilingInPlace: Bool = false
    @Published var recentLibraries: [RecentLibraryEntry] = []
    @Published var applePhotosAuthState: ApplePhotosAuthState = .notDetermined
    @Published var applePhotosAdjustedIds: Set<String> = []
    @Published var isApplePhotosPaletteBackfilling: Bool = false
    @Published var applePhotosPaletteBackfillStatus: String = ""
    @Published var applePhotosMissingPaletteCount: Int = 0

    // MARK: - Decoupled Domain Sub-Stores (eliminates monolithic AppState objectWillChange storms)
    let workbench = WorkspaceTaskStore()
    let review = ReviewSessionStore()
    let toastHud = ToastHudStore()
    let searchDSL = SearchDSLStore()
    let cloudSync = CloudSyncStore()
    let sheetRouter = SheetRouterStore()
    let agentProposals = AgentProposalsStore()
    let filterScent = FilterScentAndMUSStore()
    let warburgResonance = WarburgResonanceStore()

    let applePhotosSync = ApplePhotosSyncCoordinator()
    let lensState = WorkspaceLensState()
    let fontLensState = FontLensState()
    let lutLensState = LUTLensState()
    let videoLensState = VideoLensState()

    // Non-`@Published` forwarding accessors over `cloudSync`
    var cloudSyncState: CloudSyncState { get { cloudSync.cloudSyncState } set { cloudSync.cloudSyncState = newValue } }
    var cloudStorageSummary: CloudStorageSummary { get { cloudSync.cloudStorageSummary } set { cloudSync.cloudStorageSummary = newValue } }
    var cloudItemResidencyById: [String: CloudItemResidency] { get { cloudSync.cloudItemResidencyById } set { cloudSync.cloudItemResidencyById = newValue } }
    var cloudOnlyCount: Int { get { cloudSync.cloudOnlyCount } set { cloudSync.cloudOnlyCount = newValue } }
    var cloudConflictVersions: [CloudVersionDescriptor] { get { cloudSync.cloudConflictVersions } set { cloudSync.cloudConflictVersions = newValue } }
    var cloudSoftLeasePeer: CloudSoftLeaseInfo? { get { cloudSync.cloudSoftLeasePeer } set { cloudSync.cloudSoftLeasePeer = newValue } }
    var cloudSyncLogs: [CloudSyncLogEntry] { get { cloudSync.cloudSyncLogs } set { cloudSync.cloudSyncLogs = newValue } }
    var discoveredICloudLibraries: [URL] { get { cloudSync.discoveredICloudLibraries } set { cloudSync.discoveredICloudLibraries = newValue } }
    var isCloudSyncPaused: Bool { get { cloudSync.isCloudSyncPaused } set { cloudSync.isCloudSyncPaused = newValue } }
    var cloudFilterMode: CloudFilterMode { get { cloudSync.cloudFilterMode } set { cloudSync.cloudFilterMode = newValue } }
    var isHydratingLibraryIndex: Bool { get { cloudSync.isHydratingLibraryIndex } set { cloudSync.isHydratingLibraryIndex = newValue } }
    var cloudSyncPolicy: ICloudSyncPolicy { get { cloudSync.cloudSyncPolicy } set { cloudSync.cloudSyncPolicy = newValue } }

    // Non-`@Published` forwarding accessors over `sheetRouter`
    var showSetupWizard: LibrarySetupWizardMode? { get { sheetRouter.showSetupWizard } set { sheetRouter.showSetupWizard = newValue } }
    var showCreateVirtualSheetKind: VirtualPayloadKind? { get { sheetRouter.showCreateVirtualSheetKind } set { sheetRouter.showCreateVirtualSheetKind = newValue } }
    var showApplePhotosImportSheet: Bool { get { sheetRouter.showApplePhotosImportSheet } set { sheetRouter.showApplePhotosImportSheet = newValue } }
    var showQuickJump: Bool { get { sheetRouter.showQuickJump } set { sheetRouter.showQuickJump = newValue } }
    var quickJumpLaunchMode: QuickJumpLaunchMode { get { sheetRouter.quickJumpLaunchMode } set { sheetRouter.quickJumpLaunchMode = newValue } }
    var showShortcutCheatSheet: Bool { get { sheetRouter.showShortcutCheatSheet } set { sheetRouter.showShortcutCheatSheet = newValue } }
    var showViewOptions: Bool { get { sheetRouter.showViewOptions } set { sheetRouter.showViewOptions = newValue } }
    var showTagOntologySheet: Bool { get { sheetRouter.showTagOntologySheet } set { sheetRouter.showTagOntologySheet = newValue } }
    var showSmartRulesSheet: Bool { get { sheetRouter.showSmartRulesSheet } set { sheetRouter.showSmartRulesSheet = newValue } }
    var showAIStudioSheet: Bool { get { sheetRouter.showAIStudioSheet } set { sheetRouter.showAIStudioSheet = newValue } }
    var activeBatchSheet: BatchSheetRoute? { get { sheetRouter.activeBatchSheet } set { sheetRouter.activeBatchSheet = newValue } }
    var aiStudioTab: AIStudioTab { get { sheetRouter.aiStudioTab } set { sheetRouter.aiStudioTab = newValue } }
    var selectedSettingsTab: SettingsTab { get { sheetRouter.selectedSettingsTab } set { sheetRouter.selectedSettingsTab = newValue } }
    var showNewFolderSheet: Bool { get { sheetRouter.showNewFolderSheet } set { sheetRouter.showNewFolderSheet = newValue } }
    var newFolderParentId: String? { get { sheetRouter.newFolderParentId } set { sheetRouter.newFolderParentId = newValue } }
    var newFolderNameDraft: String { get { sheetRouter.newFolderNameDraft } set { sheetRouter.newFolderNameDraft = newValue } }
    var renameTargetItemIdx: UInt32? { get { sheetRouter.renameTargetItemIdx } set { sheetRouter.renameTargetItemIdx = newValue } }
    var renameItemDraft: String { get { sheetRouter.renameItemDraft } set { sheetRouter.renameItemDraft = newValue } }
    var renameItemAlsoRenameDiskFile: Bool { get { sheetRouter.renameItemAlsoRenameDiskFile } set { sheetRouter.renameItemAlsoRenameDiskFile = newValue } }
    var renameFolderId: String? { get { sheetRouter.renameFolderId } set { sheetRouter.renameFolderId = newValue } }
    var renameFolderDraft: String { get { sheetRouter.renameFolderDraft } set { sheetRouter.renameFolderDraft = newValue } }
    var pendingInPlaceDeleteItems: [InPlaceDeleteItem] { get { sheetRouter.pendingInPlaceDeleteItems } set { sheetRouter.pendingInPlaceDeleteItems = newValue } }
    var isPerformingInPlaceSystemTrash: Bool { get { sheetRouter.isPerformingInPlaceSystemTrash } set { sheetRouter.isPerformingInPlaceSystemTrash = newValue } }
    var inPlaceDeleteErrorMessage: String? { get { sheetRouter.inPlaceDeleteErrorMessage } set { sheetRouter.inPlaceDeleteErrorMessage = newValue } }
    var pendingInPlaceIngestDestination: PendingInPlaceIngestDestination? { get { sheetRouter.pendingInPlaceIngestDestination } set { sheetRouter.pendingInPlaceIngestDestination = newValue } }
    var contactPeekTarget: VideoContactPeekTarget? { get { sheetRouter.contactPeekTarget } set { sheetRouter.contactPeekTarget = newValue } }

    // Non-`@Published` forwarding accessors over `toastHud`
    var toastQueue: [InteractiveToastItem] { get { toastHud.toastQueue } set { toastHud.toastQueue = newValue } }
    var isToastHoverPaused: Bool { get { toastHud.isToastHoverPaused } set { toastHud.isToastHoverPaused = newValue } }
    var toastMessage: String? { get { toastHud.toastMessage } set { toastHud.toastMessage = newValue } }
    var showShelf: Bool { get { toastHud.showShelf } set { toastHud.showShelf = newValue } }
    var shelfItemIds: [String] { get { toastHud.shelfItemIds } set { toastHud.shelfItemIds = newValue } }
    var painterSourceItemIdx: UInt32? { get { toastHud.painterSourceItemIdx } set { toastHud.painterSourceItemIdx = newValue } }
    var activeSimilarityBanner: String? { get { toastHud.activeSimilarityBanner } set { toastHud.activeSimilarityBanner = newValue } }

    // Non-`@Published` forwarding accessors over `searchDSL`
    var searchText: String { get { searchDSL.searchText } set { searchDSL.searchText = newValue } }
    var filters: ActiveFilters { get { searchDSL.filters } set { searchDSL.filters = newValue } }
    var currentFacets: QueryFacets { get { searchDSL.currentFacets } set { searchDSL.currentFacets = newValue } }
    var showFilterBar: Bool { get { searchDSL.showFilterBar } set { searchDSL.showFilterBar = newValue } }
    var showAdvancedFilterDrawer: Bool { get { searchDSL.showAdvancedFilterDrawer } set { searchDSL.showAdvancedFilterDrawer = newValue } }
    var showDSLAssistPopover: Bool { get { searchDSL.showDSLAssistPopover } set { searchDSL.showDSLAssistPopover = newValue } }
    var recentSearches: [String] { get { searchDSL.recentSearches } set { searchDSL.recentSearches = newValue } }
    var searchMode: SearchMode { get { searchDSL.searchMode } set { searchDSL.searchMode = newValue } }
    var semanticNegativeQuery: String { get { searchDSL.semanticNegativeQuery } set { searchDSL.semanticNegativeQuery = newValue } }
    var semanticSensitivity: SemanticSensitivity { get { searchDSL.semanticSensitivity } set { searchDSL.semanticSensitivity = newValue } }
    var semanticReferenceItemIdx: UInt32? { get { searchDSL.semanticReferenceItemIdx } set { searchDSL.semanticReferenceItemIdx = newValue } }
    var semanticScoreById: [String: Float] { get { searchDSL.semanticScoreById } set { searchDSL.semanticScoreById = newValue } }
    var semanticLatencyMs: Double { get { searchDSL.semanticLatencyMs } set { searchDSL.semanticLatencyMs = newValue } }
    var isSemanticSearching: Bool { get { searchDSL.isSemanticSearching } set { searchDSL.isSemanticSearching = newValue } }
    var semanticStatusMessage: String? { get { searchDSL.semanticStatusMessage } set { searchDSL.semanticStatusMessage = newValue } }
    var semanticExcludedIds: Set<String> { get { searchDSL.semanticExcludedIds } set { searchDSL.semanticExcludedIds = newValue } }
    var isSemanticExcluding: Bool { get { searchDSL.isSemanticExcluding } set { searchDSL.isSemanticExcluding = newValue } }
    var isSemanticExclusionTruncated: Bool { get { searchDSL.isSemanticExclusionTruncated } set { searchDSL.isSemanticExclusionTruncated = newValue } }
    var semanticExclusionLatencyMs: Double { get { searchDSL.semanticExclusionLatencyMs } set { searchDSL.semanticExclusionLatencyMs = newValue } }
    var semanticExclusionStatusMessage: String? { get { searchDSL.semanticExclusionStatusMessage } set { searchDSL.semanticExclusionStatusMessage = newValue } }
    var activeWhitelistIds: [String]? { get { searchDSL.activeWhitelistIds } set { searchDSL.activeWhitelistIds = newValue } }
    var randSeed: UInt64 { get { searchDSL.randSeed } set { searchDSL.randSeed = newValue } }
    var videoShuffleSeed: UInt64? { get { searchDSL.videoShuffleSeed } set { searchDSL.videoShuffleSeed = newValue } }
    var watchSortOverride: WatchSortOverride? { get { searchDSL.watchSortOverride } set { searchDSL.watchSortOverride = newValue } }

    // Source-compatible read/write forwarders over coalesced `summary` snapshot
    var libraryName: String { get { summary.libraryName } set { if summary.libraryName != newValue { summary.libraryName = newValue } } }
    var libraryKind: LibraryKind {
        get { summary.libraryKind }
        set {
            guard summary.libraryKind != newValue else { return }
            var next = summary
            next.libraryKind = newValue
            next.rebuildDerivedCaches()
            summary = next
        }
    }
    var isApplePhotosLibrary: Bool { summary.sourceProvider == ApplePhotosURI.sourceProviderKey }
    var needsApplePhotosAuthorization: Bool { isApplePhotosLibrary && !applePhotosAuthState.canReadLibrary }
    var isWritable: Bool { activeReadOnlyReason == nil }
    var canUndo: Bool { get { summary.canUndo } set { if summary.canUndo != newValue { summary.canUndo = newValue } } }
    var canRedo: Bool { get { summary.canRedo } set { if summary.canRedo != newValue { summary.canRedo = newValue } } }
    var undoLabel: String { get { summary.undoLabel } set { if summary.undoLabel != newValue { summary.undoLabel = newValue } } }
    var redoLabel: String { get { summary.redoLabel } set { if summary.redoLabel != newValue { summary.redoLabel = newValue } } }
    var totalItems: Int { get { summary.totalItems } set { if summary.totalItems != newValue { summary.totalItems = newValue } } }
    var aliveCount: Int { get { summary.aliveCount } set { if summary.aliveCount != newValue { summary.aliveCount = newValue } } }
    var aliveBytes: UInt64 { get { summary.aliveBytes } set { if summary.aliveBytes != newValue { summary.aliveBytes = newValue } } }
    var inboxCount: Int { get { summary.inboxCount } set { if summary.inboxCount != newValue { summary.inboxCount = newValue } } }
    var unfiledCount: Int { get { summary.unfiledCount } set { if summary.unfiledCount != newValue { summary.unfiledCount = newValue } } }
    var untaggedCount: Int { get { summary.untaggedCount } set { if summary.untaggedCount != newValue { summary.untaggedCount = newValue } } }
    var missingCount: Int { get { summary.missingCount } set { if summary.missingCount != newValue { summary.missingCount = newValue } } }
    var deletedCount: Int { get { summary.deletedCount } set { if summary.deletedCount != newValue { summary.deletedCount = newValue } } }
    var starCounts: [Int] { get { summary.starCounts } set { if summary.starCounts != newValue { summary.starCounts = newValue } } }
    var folderTree: [FolderTreeNode] {
        get { summary.folderTree }
        set {
            guard summary.folderTree != newValue else { return }
            var next = summary
            next.folderTree = newValue
            next.rebuildDerivedCaches()
            summary = next
        }
    }
    var flatFolders: [FlatFolderItem] {
        get { summary.flatFolders }
        set {
            guard summary.flatFolders != newValue else { return }
            var next = summary
            next.flatFolders = newValue
            next.rebuildDerivedCaches()
            summary = next
        }
    }
    var folderPrivacy: [String: FolderPrivacyState] {
        get { summary.folderPrivacy }
        set {
            guard summary.folderPrivacy != newValue else { return }
            var next = summary
            next.folderPrivacy = newValue
            next.rebuildDerivedCaches()
            summary = next
        }
    }
    var isInPlaceOfflineReadOnly: Bool { get { summary.isInPlaceOfflineReadOnly } set { if summary.isInPlaceOfflineReadOnly != newValue { summary.isInPlaceOfflineReadOnly = newValue } } }
    var syncSafeMode: Bool { get { summary.syncSafeMode } set { if summary.syncSafeMode != newValue { summary.syncSafeMode = newValue } } }
    var hasSyncConflict: Bool { get { summary.hasSyncConflict } set { if summary.hasSyncConflict != newValue { summary.hasSyncConflict = newValue } } }
    var syncConflictFiles: [String] { get { summary.syncConflictFiles } set { if summary.syncConflictFiles != newValue { summary.syncConflictFiles = newValue } } }
    var isCloudSyncedPath: Bool { get { summary.isCloudSyncedPath } set { if summary.isCloudSyncedPath != newValue { summary.isCloudSyncedPath = newValue } } }
    var isICloudLibrary: Bool { get { summary.isICloudLibrary } set { if summary.isICloudLibrary != newValue { summary.isICloudLibrary = newValue } } }
    var cloudStorageKind: CloudStorageProviderKind { get { summary.cloudStorageKind } set { if summary.cloudStorageKind != newValue { summary.cloudStorageKind = newValue } } }
    var cloudCapabilities: CloudProviderCapabilities { get { summary.cloudCapabilities } set { if summary.cloudCapabilities != newValue { summary.cloudCapabilities = newValue } } }
    var isFileProviderCloudLibrary: Bool { summary.isFileProviderCloudLibrary }
    var supportsCloudHydration: Bool { summary.supportsCloudHydration }
    var supportsCloudEviction: Bool { summary.supportsCloudEviction }
    var supportsCloudSoftLease: Bool { summary.supportsCloudSoftLease }
    var supportsCloudFilePresenter: Bool { summary.supportsCloudFilePresenter }
    var supportsCloudLightweightPreviews: Bool { summary.supportsCloudLightweightPreviews }
    var supportsNSFileVersionConflicts: Bool { summary.supportsNSFileVersionConflicts }
    var cloudProviderName: String { get { summary.cloudProviderName } set { if summary.cloudProviderName != newValue { summary.cloudProviderName = newValue } } }
    var lastWriterHostName: String? { get { summary.lastWriterHostName } set { if summary.lastWriterHostName != newValue { summary.lastWriterHostName = newValue } } }
    var lastWriterTimestampMs: Int64? { get { summary.lastWriterTimestampMs } set { if summary.lastWriterTimestampMs != newValue { summary.lastWriterTimestampMs = newValue } } }
    var xmpMode: XmpSidecarMode { get { summary.xmpMode } set { if summary.xmpMode != newValue { summary.xmpMode = newValue } } }
    var smartFolders: [SmartFolderItem] { get { summary.smartFolders } set { summary.smartFolders = newValue } }
    var tags: [SidebarTag] {
        get { summary.tags }
        set {
            guard summary.tags != newValue else { return }
            var next = summary
            next.tags = newValue
            next.rebuildDerivedCaches()
            summary = next
        }
    }
    var tagGroups: [TagGroupItem] { get { summary.tagGroups } set { if summary.tagGroups != newValue { summary.tagGroups = newValue } } }
    var exts: [SidebarExt] { get { summary.exts } set { if summary.exts != newValue { summary.exts = newValue } } }
    var formatCounts: [FormatStat] { get { summary.formatCounts } set { if summary.formatCounts != newValue { summary.formatCounts = newValue } } }
    var domainCounts: [DomainStat] { get { summary.domainCounts } set { if summary.domainCounts != newValue { summary.domainCounts = newValue } } }

    // MARK: - Navigation, Search, Filters & View Preferences
    @Published var scope: SidebarScope = .all {
        didSet {
            if oldValue == .inbox && scope != .inbox { workbench.inboxBatch = nil }
        }
    }
    let peopleWorkspace = PeopleWorkspace()
    @Published var peopleBrowseState: PeopleBrowseState = PeopleBrowseState()
    @Published var sortField: SortField = .btime
    @Published var sortDirection: SortDirection = .desc

    @Published var appearanceMode: AppearanceMode {
        didSet {
            guard oldValue != appearanceMode else { return }
            if shouldPersistUserPreferences {
                UserDefaults.standard.set(appearanceMode.rawValue, forKey: "trove.appearanceMode")
            }
            applyAppearance()
        }
    }

    @Published var appIconStyle: AppIconStyle {
        didSet {
            guard oldValue != appIconStyle else { return }
            if shouldPersistUserPreferences {
                UserDefaults.standard.set(appIconStyle.rawValue, forKey: "trove.appIconStyle")
            }
            applyAppIcon()
            for session in WorkspaceWindowManager.shared.sessions.values where session !== self {
                if session.appIconStyle != appIconStyle {
                    session.appIconStyle = appIconStyle
                }
            }
        }
    }

    /// Single source of truth for canvas layout, card metrics, and overlay display options.
    @Published var displayOptions: CanvasDisplayOptions

    /// Boolean bridge over `displayOptions.hdrDisplayMode` (single source of truth for EDR/HDR preview).
    var enableHDRPreview: Bool {
        get { displayOptions.hdrDisplayMode != .sdrReference }
        set {
            var next = displayOptions
            next.hdrDisplayMode = newValue ? .auto : .sdrReference
            updateDisplayOptions(next, relayout: false)
        }
    }

    var layoutMode: WallLayoutMode { displayOptions.layoutMode }
    var cardWidth: Float { Float(displayOptions.cardWidth) }
    var gridFitMode: GridFitMode { displayOptions.fitMode }
    var showCaptions: Bool { displayOptions.showCaptions }

    @Published var workspacePresets: [WorkspaceScenePreset] = []
    @Published var activeWorkspacePresetId: String? = nil
    @Published var compareItemIndices: [UInt32]? = nil
    @Published var surveyItemIndices: [UInt32]? = nil
    @Published var isSafeModeActive: Bool = TroveDiagnostics.launchedInSafeMode
    @Published var customFolderColors: [String: String] = [:]
    @Published var itemRotationQuarters: [String: Int] = [:]
    @Published var lightboxStageBackground: LightboxStageBackground = .auto {
        didSet {
            guard oldValue != lightboxStageBackground else { return }
            if shouldPersistUserPreferences {
                UserDefaults.standard.set(lightboxStageBackground.rawValue, forKey: "trove.lightbox.stageBackground")
            }
        }
    }
    @Published var spaceOpenAction: AssetOpenAction = .lightbox {
        didSet {
            guard oldValue != spaceOpenAction else { return }
            if shouldPersistUserPreferences {
                UserDefaults.standard.set(spaceOpenAction.rawValue, forKey: Self.spaceOpenActionDefaultsKey)
            }
        }
    }
    @Published var enterOpenAction: AssetOpenAction = .lightbox {
        didSet {
            guard oldValue != enterOpenAction else { return }
            if shouldPersistUserPreferences {
                UserDefaults.standard.set(enterOpenAction.rawValue, forKey: Self.enterOpenActionDefaultsKey)
            }
        }
    }
    @Published var doubleClickOpenAction: AssetOpenAction = .lightbox {
        didSet {
            guard oldValue != doubleClickOpenAction else { return }
            if shouldPersistUserPreferences {
                UserDefaults.standard.set(doubleClickOpenAction.rawValue, forKey: Self.doubleClickOpenActionDefaultsKey)
            }
        }
    }

    static let spaceOpenActionDefaultsKey = "trove.openAction.space"
    static let enterOpenActionDefaultsKey = "trove.openAction.enter"
    static let doubleClickOpenActionDefaultsKey = "trove.openAction.doubleClick"
    static let inspectorPresentedDefaultsKey = "trove.inspector.isPresented"
    static let skipInPlaceHideConfirmDefaultsKey = "trove.inPlace.skipHideConfirm"

    @Published var skipInPlaceHideConfirm: Bool = false {
        didSet {
            guard oldValue != skipInPlaceHideConfirm else { return }
            if shouldPersistUserPreferences {
                UserDefaults.standard.set(skipInPlaceHideConfirm, forKey: Self.skipInPlaceHideConfirmDefaultsKey)
            }
        }
    }

    func setSkipInPlaceHideConfirm(_ skip: Bool) {
        if shouldPersistUserPreferences {
            WorkspaceWindowManager.shared.setSkipInPlaceHideConfirm(skip, originatingSession: self)
        } else {
            skipInPlaceHideConfirm = skip
        }
    }

    var assetOpenPreferences: AssetOpenPreferences {
        get {
            AssetOpenPreferences(
                space: spaceOpenAction,
                enter: enterOpenAction,
                doubleClick: doubleClickOpenAction
            )
        }
        set {
            spaceOpenAction = newValue.space
            enterOpenAction = newValue.enter
            doubleClickOpenAction = newValue.doubleClick
        }
    }

    func resetAssetOpenActions() {
        assetOpenPreferences = .default
    }
    @Published var keepMenuBarResident: Bool = false {
        didSet {
            guard oldValue != keepMenuBarResident else { return }
            if shouldPersistUserPreferences {
                UserDefaults.standard.set(keepMenuBarResident, forKey: "trove.app.keepMenuBarResident")
            }
        }
    }
    @Published var languagePreference: TroveLanguagePreference = TroveL10n.preference {
        didSet {
            if oldValue != languagePreference {
                TroveL10n.preference = languagePreference
                objectWillChange.send()
            }
        }
    }
    @Published var activeMoodboardId: String? = nil
    @Published var collapsedGroupKeys: Set<String> = []

    var showInspector: Bool {
        get { inspector.isPresented }
        set { inspector.isPresented = newValue }
    }

    @Published var canGoBack: Bool = false
    @Published var canGoForward: Bool = false

    // MARK: - Query & Selection
    @Published var matchedTotal: Int = 0
    @Published var matchedBytes: UInt64 = 0
    var layoutCols: Int = 1 {
        didSet { if oldValue != layoutCols { syncHudState() } }
    }
    @Published var layoutRevision: UInt64 = 0 {
        didSet { if oldValue != layoutRevision { syncHudState() } }
    }

    let selectionState = SelectionState()

    /// Non-`@Published` forwarding accessors over `selectionState` so high-frequency selection
    /// updates never emit `AppState.objectWillChange` while keeping full source compatibility.
    var selectedItemIndices: Set<UInt32> {
        get { selectionState.selectedItemIndices }
        set {
            guard selectionState.selectedItemIndices != newValue else { return }
            selectionState.selectionVersion &+= 1
            selectionState.selectedItemIndices = newValue
            syncHudState()
            wallView?.requestRender()
            listView?.syncState()
        }
    }
    var primarySelectedIndex: UInt32? {
        get { selectionState.primarySelectedIndex }
        set {
            guard selectionState.primarySelectedIndex != newValue else { return }
            selectionState.selectionVersion &+= 1
            selectionState.primarySelectedIndex = newValue
            wallView?.requestRender()
        }
    }
    /// Last library selection preserved when entering `.moodboards` so "添加已选" works seamlessly.
    @Published var preservedLibrarySelection: [Int] = []
    var preservedLibrarySelectionIds: [String] = []
    let hudState = WallHudState()

    // MARK: - Modal / Overlay State
    @Published var lightboxItemIdx: UInt32?
    @Published var lightboxHighlightPersonId: String? = nil

    var pendingInPlaceDeleteOnConfirmed: (@MainActor () -> Void)? = nil
    var pendingInPlaceIngestContinuation: (@MainActor (String?) -> Void)? = nil

    // MARK: - Practical Collector Closed-Loop State (Privacy Vault, Highlight Reel, Shuffle, Storyboard Peek)

    struct VideoContactPeekTarget: Identifiable, Equatable, Sendable {
        let id: String
        let itemIdx: Int
        let itemId: String
        let title: String
        let filePath: String
        let duration: Double
        let width: Int
        let height: Int
    }

    enum WatchSortOverride: String, CaseIterable, Identifiable, Codable {
        case playCount = "playcount"
        case lastViewed = "lastviewed"

        var id: String { rawValue }

        var label: String {
            switch self {
            case .playCount:
                return TroveL10n.t("sort.play_count", fallback: "观看次数")
            case .lastViewed:
                return TroveL10n.t("sort.last_viewed", fallback: "最近观看")
            }
        }
    }

    let privacyVault = PrivacyVaultController.shared
    let highlightReel = HighlightReelState()

    // MARK: - Core Subsystems & Handles
    let inspector = InspectorState()
    let mediaPipeline: MediaDecodePipeline?
    var initialBakeTask: Task<Void, Never>?
    let extendedMeta = ExtendedMetadataStore()
    let vision = VisionIntelligence()
    let aiModels = AIModelManager()
    let semanticEngine = SemanticSearchEngine()
    let visualRecipe = VisualRecipeSessionStore()
    let faceEngine = FaceRecognitionEngine()
    let backgroundAIQueue: BackgroundAIQueue
    let libraryOps: LibraryOperationsController
    let exportController: BackgroundExportController
    let duplicateController: DuplicateScanController
    let importController = ImportPipelineController()
    let ingestManager = IngestManager()
    var cloudProvider: CloudStorageProvider
    let cloudHydration = ICloudHydrationManager()
    let cloudSoftLease = ICloudSoftLeaseManager()
    let cloudMigrator = ICloudLibraryMigrator()
    let cloudKVS = ICloudKVSBridge()
    var cloudPresentedURL: URL? = nil
    var cloudStatusRefreshTask: Task<Void, Never>? = nil
    var openLibraryHydrationTask: Task<Void, Never>? = nil

    var preSimilaritySortField: SortField? = nil
    var preSimilaritySortDirection: SortDirection? = nil
    var semanticSearchTask: Task<Void, Never>?
    var semanticExclusionTask: Task<Void, Never>?
    var libraryWatcher: LibraryWatcher?
    var libHandle: TroveLibraryHandle?
    var queryHandle: TroveQueryHandle?
    var layoutHandle: TroveLayoutHandle?
    var itemIdToIndexCache: [String: UInt32] = [:]
    var itemIdToIndexRev: UInt64 = UInt64.max
    var openGeneration: UInt64 = 0

    struct ViewMetaSyncKey: Equatable {
        let libPtr: OpaquePointer
        let metaRevision: UInt64
        let collapsedGroups: Set<String>
        let collapseStacks: Bool
    }
    var lastSyncedViewMetaKey: ViewMetaSyncKey?

    struct QueryContextSignature: Equatable {
        let libraryPath: String
        let scope: SidebarScope
        let searchText: String
        let filters: ActiveFilters
        let activeWhitelistIds: [String]?
        let cloudFilterMode: CloudFilterMode
    }

    struct NavigationSelectionSnapshot: Equatable {
        let itemIds: [String]
        let primaryItemId: String?
        static let empty = NavigationSelectionSnapshot(itemIds: [], primaryItemId: nil)
    }

    enum RepeatableQuickAction: Equatable {
        case addToFolder(folderId: String, folderName: String)
        case moveToFolder(folderId: String, folderName: String)
        case addTags([String])
        case removeTags([String])

        var displayLabel: String {
            switch self {
            case .addToFolder(_, let name):
                return TroveL10n.f("quickaction.repeat.add_folder", fallback: "归档到「%@」", name)
            case .moveToFolder(_, let name):
                return TroveL10n.f("quickaction.repeat.move_folder", fallback: "移动到「%@」", name)
            case .addTags(let tags):
                return TroveL10n.f("quickaction.repeat.add_tags", fallback: "添加标签 %@", tags.map { "#\($0)" }.joined(separator: " "))
            case .removeTags(let tags):
                return TroveL10n.f("quickaction.repeat.remove_tags", fallback: "移除标签 %@", tags.map { "#\($0)" }.joined(separator: " "))
            }
        }
    }

    weak var wallView: MetalWallHostView?
    weak var listView: NativeListTableHostView?
    var pendingScrollAnchor: (itemIdx: UInt32, offsetY: Float)?
    var lastQueryContextSignature: QueryContextSignature?
    var pendingPostRemovalSelectionPos: Int?
    var pendingPostRemovalLightboxPos: Int?
    var lastRepeatableQuickAction: RepeatableQuickAction?
    @Published var quickJumpHistoryVersion: UInt64 = 0
    var quickJumpUseCounts = UserDefaults.standard.dictionary(forKey: "trove.quickJump.mru") as? [String: Int] ?? [:]
    var quickJumpRecentOrder: [String] = (UserDefaults.standard.stringArray(forKey: "trove.quickJump.mruRecent") ?? [])

    var viewportWidth: Float = 960.0 {
        didSet { if abs(oldValue - viewportWidth) > 0.5 { syncHudState() } }
    }
    var navigation = NavigationHistory()
    let queryLifecycle = QueryLifecycle()
    var isRestoringNavigationSnapshot: Bool { queryLifecycle.restoringHistory }
    let writeQueue = DispatchQueue(label: "com.trove.native.write", qos: .userInitiated)
    var inspectorLoadTask: Task<Void, Never>?
    var inspectorPreviewTask: Task<Void, Never>?
    var inspectorLoadGeneration: UInt64 = 0
    var searchDebounceTask: Task<Void, Never>?
    var displayOptionsSaveWorkItem: DispatchWorkItem?
    var recentLibrariesSaveWorkItem: DispatchWorkItem?
    private var cancellables: Set<AnyCancellable> = []

    var shouldPersistUserPreferences: Bool {
        #if TROVE_VERIFY
        return !isLiveUITestMode
        #else
        return true
        #endif
    }

    var sortKey: String {
        if let seed = videoShuffleSeed {
            return "random_seed_\(seed)"
        }
        if let ov = watchSortOverride {
            return "\(ov.rawValue)_\(sortDirection.rawValue)"
        }
        return "\(sortField.rawValue)_\(sortDirection.rawValue)"
    }

    init(
        windowSessionId: UUID = UUID(),
        isPrimaryWindowSession: Bool = true,
        cloudProvider: CloudStorageProvider = FileProviderStorageAdapter.shared
    ) {
        self.windowSessionId = windowSessionId
        self.isPrimaryWindowSession = isPrimaryWindowSession
        self.cloudProvider = cloudProvider
        self.backgroundAIQueue = BackgroundAIQueue(sessionId: windowSessionId)
        self.libraryOps = LibraryOperationsController(sessionId: windowSessionId)
        self.exportController = BackgroundExportController(sessionId: windowSessionId)
        self.duplicateController = DuplicateScanController(sessionId: windowSessionId)
        if TroveBackgroundScheduler.shared.resolveSessionQueue == nil {
            TroveBackgroundScheduler.shared.resolveSessionQueue = { $0.backgroundAIQueue }
        }

        LegacyDefaultsMigrator.migrateIfNeeded()
        let ud = UserDefaults.standard
        self.displayOptions = CanvasDisplayOptions.load()
        self.appearanceMode = AppearanceMode(rawValue: ud.string(forKey: "trove.appearanceMode") ?? "") ?? .system
        self.appIconStyle = AppIconStyle(rawValue: ud.string(forKey: "trove.appIconStyle") ?? "") ?? .emerald
        self.keepMenuBarResident = ud.bool(forKey: "trove.app.keepMenuBarResident")
        #if !TROVE_VERIFY
        if let savedInspector = ud.object(forKey: Self.inspectorPresentedDefaultsKey) as? Bool {
            self.inspector.isPresented = savedInspector
        }
        self.skipInPlaceHideConfirm = ud.bool(forKey: Self.skipInPlaceHideConfirmDefaultsKey)
        #endif
        if let rawBg = ud.string(forKey: "trove.lightbox.stageBackground"),
           let bg = LightboxStageBackground(rawValue: rawBg)
        {
            self.lightboxStageBackground = bg
        }
        if let rawSpace = ud.string(forKey: Self.spaceOpenActionDefaultsKey),
           let act = AssetOpenAction(rawValue: rawSpace)
        {
            self.spaceOpenAction = act
        }
        if let rawEnter = ud.string(forKey: Self.enterOpenActionDefaultsKey),
           let act = AssetOpenAction(rawValue: rawEnter)
        {
            self.enterOpenAction = act
        }
        if let rawDouble = ud.string(forKey: Self.doubleClickOpenActionDefaultsKey),
           let act = AssetOpenAction(rawValue: rawDouble)
        {
            self.doubleClickOpenAction = act
        }
        if let dev = TroveMetalCapabilities.sharedDevice {
            self.mediaPipeline = MediaDecodePipeline(device: dev, diskCacheDir: TrovePaths.nativeThumbCacheDir())
        } else {
            self.mediaPipeline = nil
        }

        TroveDiagnostics.shared.log(
            "AppState init (safeMode=\(TroveDiagnostics.launchedInSafeMode), menuBarResident=\(self.keepMenuBarResident), cloudTier=\(ICloudEntitlements.current.activeTierSummary))",
            level: .info,
            category: .app
        )

        Task.detached(priority: .background) {
            TrovePaths.applyBackupExclusionsIfNeeded()
        }

        self.searchDSL.shouldPersistPreferences = { [weak self] in
            self?.shouldPersistUserPreferences ?? true
        }

        // Forward child ObservableObject updates only for sub-stores read directly via `@ObservedObject var appState`.
        // `toastHud`, `searchDSL`, `cloudSync`, `cloudHydration`, `sheetRouter`, `cloudMigrator`, and `cloudKVS` are observed
        // directly by their UI consumers so high-frequency transient updates never broadcast across `AppState`.
        forwardChanges(from: extendedMeta)
        forwardChanges(from: lensState)
        forwardChanges(from: videoLensState)
        forwardChanges(from: privacyVault)
        forwardChanges(from: highlightReel)

        // Edge-triggered low-frequency read-only transitions from `cloudSync` so any view reading
        // `appState.activeReadOnlyReason` / `appState.readOnlyReasonMessage` updates without idle OWC storms.
        cloudSync.$cloudConflictVersions
            .map(\.isEmpty)
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        cloudSync.$isHydratingLibraryIndex
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        cloudSync.$cloudSoftLeasePeer
            .map { $0?.hostName }
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)

        extendedMeta.onHistoryUpdated = { [weak self] hist in
            guard let self else { return }
            var next = self.summary
            next.canUndo = hist.canUndo
            next.canRedo = hist.canRedo
            next.undoLabel = hist.undoLabel
            next.redoLabel = hist.redoLabel
            if self.summary != next {
                self.summary = next
            }
        }
        extendedMeta.onMutationError = { [weak self] msg in
            self?.showToast(msg, severity: .error)
        }
        extendedMeta.canMutateManagedStore = { [weak self] in
            self?.isWritable ?? false
        }

        NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)
            .sink { [weak self] _ in
                self?.flushDisplayOptionsSync()
                self?.flushRecentLibrariesSync()
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in
                self?.refreshWritableStatus(silent: true)
                self?.refreshCloudStatus(silent: true)
                self?.onAppDidBecomeActiveApplePhotosCheck()
            }
            .store(in: &cancellables)

        inspector.$isPresented
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] presented in
                guard let self, self.shouldPersistUserPreferences else { return }
                UserDefaults.standard.set(presented, forKey: Self.inspectorPresentedDefaultsKey)
            }
            .store(in: &cancellables)

        inspector.$selectedDetail
            .sink { [weak self] det in
                guard let self,
                      self.selectedItemIndices.count == 1,
                      let idx = self.primarySelectedIndex ?? self.selectedItemIndices.first,
                      self.inspector.selectedItemIdx == idx,
                      let det
                else { return }
                let star = max(0, min(5, (det["star"] as? Int) ?? 0))
                if self.hudState.primarySelectionStar != star {
                    self.hudState.primarySelectionStar = star
                }
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: NSNotification.Name.NSUbiquityIdentityDidChange)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.refreshDiscoveredICloudLibraries()
                    self?.refreshCloudStatus(silent: true)
                }
            }
            .store(in: &cancellables)

        // Clear loaded CoreML models whenever the user installs, imports, or deletes a pack.
        aiModels.onPackMutated = { [weak self] domain in
            guard let self else { return }
            let url = self.libraryPath.isEmpty ? nil : URL(fileURLWithPath: self.libraryPath)
            switch domain {
            case .semantic:
                self.cancelSemanticSearchForModelChange()
                self.semanticEngine.invalidateRuntime()
                self.semanticEngine.loadForLibrary(nil)
                if let url {
                    self.semanticEngine.loadForLibrary(url, packId: self.aiModels.activeSemanticPackId)
                }
            case .face:
                let replacingCatalog = !self.faceEngine.people.isEmpty
                self.faceEngine.invalidateRuntime()
                self.peopleWorkspace.reset()
                self.peopleBrowseState = PeopleBrowseState()
                if replacingCatalog {
                    _ = self.libHandle?.replacePeopleMap([:])
                    self.fallbackFromRemovedPersonScope(validLabels: [])
                }
                self.faceEngine.loadForLibrary(url, appState: self)
                if replacingCatalog && self.filters.peopleQuery == nil {
                    self.runQueryAndLayout()
                }
            }
        }

        loadRecentLibraries()
        loadWorkspacePresetsForCurrentLibrary()
        fontLensState.onRenderParamsChanged = { [weak self] in
            self?.wallView?.requestRender()
        }
        lutLensState.onRenderParamsChanged = { [weak self] in
            self?.wallView?.requestRender()
        }
        videoLensState.onFiltersChanged = { [weak self] in
            self?.runQueryAndLayout()
        }
        videoLensState.onDisplayModeChanged = { [weak self] in
            guard let self else { return }
            if self.videoLensState.displayMode != .filmstrip {
                self.wallView?.releaseVideoFilmstripCache()
            }
            self.pendingScrollAnchor = self.captureActiveScrollAnchor()
            self.recomputeLayoutOnly()
        }
        videoLensState.onHoverAudioChanged = { [weak self] in
            self?.wallView?.requestRender()
        }
        ingestManager.isPrimaryHTTPPortOwner = isPrimaryWindowSession
        ingestManager.attach(appState: self)
        cloudKVS.attach(appState: self)
        refreshDiscoveredICloudLibraries()
        applyAppearance()
        applyAppIcon()
    }

    /// Gracefully flushes derived state, stops background AI/watchers/ingest, runs WAL checkpoint,
    /// and releases Rust/Metal resources when closing a window session or quitting.
    /// When `keepIngestAlive == true` (last window closed in menu-bar resident mode), preserves
    /// `libHandle` and `ingestManager` (`127.0.0.1:8770` + Watch Folder) while flushing metadata,
    /// checkpointing WAL, and releasing GPU wall caches.
    func shutdownSession(synchronousCheckpoint: Bool = false, keepIngestAlive: Bool = false) {
        rememberCurrentWorkspace()
        workbench.flush()
        review.flush()
        flushDisplayOptionsSync()
        flushRecentLibrariesSync()
        cancelPendingSearch()
        inspectorLoadTask?.cancel()
        inspectorLoadTask = nil
        inspectorPreviewTask?.cancel()
        inspectorPreviewTask = nil
        toastHud.cancelTasks()
        extendedMeta.flushSync()
        VideoWatchTracker.shared.flushAndEndSession(lib: libHandle, isReadOnly: !isWritable)
        if !keepIngestAlive {
            privacyVault.removeVaultStateListener(id: windowSessionId)
        }
        privacyVault.lockVault(libraryKey: currentVaultLibraryKey)
        highlightReel.stop()
        contactPeekTarget = nil
        Task { await VideoContactPeekCache.shared.clearCache() }
        _ = checkpointCurrentLibrary(truncate: true, synchronous: synchronousCheckpoint)
        initialBakeTask?.cancel()
        initialBakeTask = nil
        if keepIngestAlive {
            mediaPipeline?.clear()
        } else {
            mediaPipeline?.unbindLibrary()
        }
        AmbientAudioEngine.shared.stop()
        AudioHoverPreviewController.shared.stopImmediately()
        wallView?.releaseFontLiveWallCache()
        wallView?.releaseVideoFilmstripCache()
        lutLensState.releaseAll()

        guard !keepIngestAlive else {
            wallView = nil
            listView = nil
            return
        }

        backgroundAIQueue.resetForLibraryChange()
        TroveBackgroundScheduler.shared.releaseFallbackQueue(for: self)
        libraryOps.cancelAllForTermination()
        exportController.cancelAllForTermination()
        duplicateController.resetForLibraryChange()
        applePhotosSync.cancelActiveSync()
        let sidPrefix = String(windowSessionId.uuidString.prefix(8))
        TroveBackgroundScheduler.shared.finishTask(id: "lib.open.\(sidPrefix)")
        TroveBackgroundScheduler.shared.finishTask(id: "reconcile.inplace.\(sidPrefix)")
        TroveBackgroundScheduler.shared.finishTask(id: "inplace.trash.\(sidPrefix)")
        importController.cancelCurrentImport()
        cloudStatusRefreshTask?.cancel()
        cloudStatusRefreshTask = nil
        openLibraryHydrationTask?.cancel()
        openLibraryHydrationTask = nil
        cloudHydration.cancelAll(provider: cloudProvider)
        cloudMigrator.cancel()
        if !libraryPath.isEmpty && supportsCloudSoftLease {
            cloudSoftLease.release(libraryURL: URL(fileURLWithPath: libraryPath))
        }
        WorkspaceWindowManager.shared.unregisterCloudPresenter(for: self)
        cloudKVS.detach()
        ingestManager.shutdown()
        libraryWatcher?.stop()
        libraryWatcher = nil
        agentProposals.stopWatching()
        filterScent.reset()
        warburgResonance.reset()
        queryHandle = nil
        layoutHandle = nil
        workbench.bind(libraryID: "")
        review.bind(libraryID: "")
        libHandle = nil
        canvasError = nil
        peopleBrowseState = PeopleBrowseState()
        peopleWorkspace.reset()
    }

    func toggleFloatingMoodboard(boardId: String? = nil) {
        FloatingMoodboardController.shared.toggle(appState: self, boardId: boardId ?? activeMoodboardId)
    }

    func openFloatingMoodboard(boardId: String? = nil) {
        _ = FloatingMoodboardController.shared.show(appState: self, boardId: boardId ?? activeMoodboardId)
    }

    /// Computes live AI & MCP privacy firewall counts off the MainActor for settings UI and diagnostics.
    func computePrivacyFirewallStats() async -> PrivacyFirewallStats {
        guard let lib = libHandle else { return .empty }
        let mcpFolders = restrictedMCPFolderIds()
        let aiFolders = restrictedAIFolderIds()
        let mcpFolderCount = mcpFolders.count
        let aiFolderCount = aiFolders.count

        return await Task.detached(priority: .utility) {
            let total = lib.itemCount
            var alive = 0
            var mcpHiddenAssets = 0
            var aiBlockedAssets = 0
            for i in 0..<total {
                guard let brief = lib.itemBrief(itemIdx: UInt32(i)), brief.isDeleted != true else {
                    continue
                }
                alive += 1
                let flags = brief.parsedPrivacyFlags
                let folderBlocksMCP = !mcpFolders.isEmpty && brief.folders.contains { mcpFolders.contains($0) }
                let folderBlocksAI = !aiFolders.isEmpty && brief.folders.contains { aiFolders.contains($0) }
                if !flags.mcpVisible || folderBlocksMCP {
                    mcpHiddenAssets += 1
                }
                if !flags.aiIndexingAllowed || folderBlocksAI {
                    aiBlockedAssets += 1
                }
            }
            return PrivacyFirewallStats(
                mcpHiddenFolderCount: mcpFolderCount,
                aiBlockedFolderCount: aiFolderCount,
                mcpHiddenAssetCount: mcpHiddenAssets,
                aiBlockedAssetCount: aiBlockedAssets,
                totalAliveAssets: alive
            )
        }.value
    }

    func applyAppearance() {
        NSApp?.appearance = appearanceMode.preferredNSAppearance
    }

    func applyAppIcon() {
        TroveAppIconRenderer.apply(style: appIconStyle)
    }

    func toggleInspector() {
        if #available(macOS 14.0, *) {
            if !NSApp.sendAction(#selector(NSSplitViewController.toggleInspector(_:)), to: nil, from: nil) {
                inspector.isPresented.toggle()
            }
        } else {
            inspector.isPresented.toggle()
        }
    }

    func syncHudState() {
        let sc = selectedItemIndices.count
        let hasSel = sc >= 1
        let batch = sc >= 2
        var nextStar = 0
        var nextTriage = 0
        var nextUnanimousStar: Int? = nil
        var nextUnanimousTriage: Int? = nil
        if sc == 1, let idx = selectedItemIndices.first, let lib = libHandle {
            if inspector.selectedItemIdx == idx, let detStar = inspector.selectedDetail?["star"] as? Int {
                nextStar = max(0, min(5, detStar))
            } else if let brief = lib.itemBrief(itemIdx: idx) {
                nextStar = max(0, min(5, brief.star ?? 0))
            }
            if let iid = lib.itemId(itemIdx: idx) {
                nextTriage = extendedMeta.triageFlag(for: iid).rawValue
            }
            nextUnanimousStar = nextStar
            nextUnanimousTriage = nextTriage
        } else if sc >= 2, sc <= 256, let lib = libHandle {
            var starSame = true
            var firstStar: Int? = nil
            var triageSame = true
            var firstTriage: Int? = nil
            for idx in selectedItemIndices {
                if starSame {
                    let s = max(0, min(5, lib.itemBrief(itemIdx: idx)?.star ?? 0))
                    if let first = firstStar {
                        if first != s { starSame = false }
                    } else {
                        firstStar = s
                    }
                }
                if triageSame {
                    let t: Int = lib.itemId(itemIdx: idx).map { extendedMeta.triageFlag(for: $0).rawValue } ?? 0
                    if let first = firstTriage {
                        if first != t { triageSame = false }
                    } else {
                        firstTriage = t
                    }
                }
                if !starSame && !triageSame { break }
            }
            if starSame { nextUnanimousStar = firstStar }
            if triageSame { nextUnanimousTriage = firstTriage }
        }
        if hudState.selectedCount != sc { hudState.selectedCount = sc }
        if hudState.hasSelection != hasSel { hudState.hasSelection = hasSel }
        if hudState.hasBatchSelection != batch { hudState.hasBatchSelection = batch }
        if hudState.primarySelectionStar != nextStar { hudState.primarySelectionStar = nextStar }
        if hudState.primarySelectionTriage != nextTriage { hudState.primarySelectionTriage = nextTriage }
        if hudState.unanimousSelectionStar != nextUnanimousStar { hudState.unanimousSelectionStar = nextUnanimousStar }
        if hudState.unanimousSelectionTriage != nextUnanimousTriage { hudState.unanimousSelectionTriage = nextUnanimousTriage }
        if hudState.layoutCols != layoutCols { hudState.layoutCols = layoutCols }
        if hudState.layoutRevision != layoutRevision { hudState.layoutRevision = layoutRevision }
        if abs(hudState.viewportWidth - viewportWidth) > 0.5 { hudState.viewportWidth = viewportWidth }
    }

    func openAIStudio(tab: AIStudioTab = .overview) {
        aiStudioTab = tab
        showAIStudioSheet = true
    }

    func openSetupWizard(_ mode: LibrarySetupWizardMode) {
        sheetRouter.wizardInitialImportURLs = []
        sheetRouter.wizardInitialMountURL = nil
        showSetupWizard = mode
    }

    func openSetupWizardWithImportURLs(_ urls: [URL]) {
        sheetRouter.wizardInitialMountURL = nil
        sheetRouter.wizardInitialImportURLs = urls
        showSetupWizard = .create
    }

    func openSetupWizardWithMountURL(_ url: URL) {
        sheetRouter.wizardInitialImportURLs = []
        sheetRouter.wizardInitialMountURL = url
        showSetupWizard = .mountInPlace
    }

    var isDemoLibrary: Bool {
        DemoLibraryGenerator.isDemoLibraryPath(libraryPath)
    }

    var isListCanvasActive: Bool {
        effectiveLayoutModeRaw == WallLayoutMode.list.rawValue
    }

    func captureActiveScrollAnchor() -> (itemIdx: UInt32, offsetY: Float)? {
        if isFaceGrid { return peopleWorkspace.assetAnchor }
        if isListCanvasActive {
            return listView?.captureScrollAnchor() ?? wallView?.captureScrollAnchor()
        }
        return wallView?.captureScrollAnchor()
    }

    /// Restores keyboard first responder to the active browsing canvas (Wall or List)
    /// after dismissing transient overlays (Quick Jump, Cheat Sheet, Search, DSL Assist).
    func restoreCanvasFocus() {
        guard libHandle != nil, !scope.isNonWallScope, !isFaceGrid, !showQuickJump, !showShortcutCheatSheet else { return }
        let targetWin = WorkspaceWindowManager.shared.window(for: windowSessionId)
            ?? wallView?.window
            ?? listView?.window
            ?? NSApp.keyWindow
        guard let win = targetWin, win.attachedSheet == nil else { return }
        if isListCanvasActive, let lv = listView, lv.window === win {
            if let tv = Self.firstFocusableTableView(in: lv) {
                win.makeFirstResponder(tv)
            } else {
                win.makeFirstResponder(lv)
            }
        } else if let wv = wallView, wv.window === win {
            win.makeFirstResponder(wv.documentView)
        }
    }

    private static func firstFocusableTableView(in root: NSView) -> NSTableView? {
        if let tv = root as? NSTableView { return tv }
        for sub in root.subviews {
            if let found = firstFocusableTableView(in: sub) {
                return found
            }
        }
        return nil
    }

    func openLibraryManager() {
        WorkspaceWindowManager.shared.openLibraryManager(from: self)
    }

    func dismissLibraryManagerAndRun(_ action: @escaping @MainActor () -> Void) {
        WorkspaceWindowManager.shared.dismissLibraryManagerAndRun(from: self, action)
    }

    func openBatchSheet(_ route: BatchSheetRoute) {
        activeBatchSheet = route
    }

    func openExportSheet(itemIds: [String]? = nil) {
        activeBatchSheet = .export(itemIds: itemIds)
    }

    var undoMenuTitle: String {
        if canUndo && !undoLabel.isEmpty {
            return TroveL10n.f("undo.with_label", fallback: "撤销 %@", undoLabel)
        }
        return TroveL10n.t("menu.undo", fallback: "撤销")
    }

    var redoMenuTitle: String {
        if canRedo && !redoLabel.isEmpty {
            return TroveL10n.f("redo.with_label", fallback: "重做 %@", redoLabel)
        }
        return TroveL10n.t("menu.redo", fallback: "重做")
    }

    var supportsRedo: Bool {
        libraryKind != .eagleLegacy
    }

    var isInPlaceLibrary: Bool {
        libraryKind == .inPlaceFolder
    }

    var physicalFolderTree: [FolderTreeNode] {
        folderTree.filter(\.isPhysicalFS)
    }

    var virtualFolderTree: [FolderTreeNode] {
        folderTree.filter(\.isVirtual)
    }

    /// Writable flat folders only: excludes read-only physical filesystem mirrors in In-Place mode.
    var writableFolders: [FlatFolderItem] {
        summary.writableFolders
    }

    /// Writable folder tree only: excludes read-only physical filesystem mirrors in In-Place mode.
    var writableFolderTree: [FolderTreeNode] {
        if libraryKind == .inPlaceFolder {
            return folderTree.filter { !$0.isPhysicalFS }
        }
        return folderTree
    }

    /// True when the active sidebar scope is a read-only In-Place physical filesystem mirror folder.
    var isViewingReadOnlyPhysicalFolder: Bool {
        guard libraryKind == .inPlaceFolder, case .folder(let fid) = scope else { return false }
        return summary.folderById[fid]?.isPhysicalFS == true
    }

    /// Returns the active scope's folder ID only when it accepts writable asset assignments
    /// (excludes read-only physical filesystem mirrors in In-Place mode).
    var activeWritableScopeFolderId: String? {
        guard case .folder(let fid) = scope else { return nil }
        if libraryKind == .inPlaceFolder,
           summary.folderById[fid]?.isPhysicalFS == true
        {
            return nil
        }
        return fid
    }

    var trashScopeTitle: String {
        libraryKind == .inPlaceFolder
            ? TroveL10n.t("term.hidden_assets", fallback: "已隐藏素材")
            : TroveL10n.t("term.trash", fallback: "废纸篓")
    }

    var trashScopeSymbol: String {
        libraryKind == .inPlaceFolder ? "eye.slash" : "trash"
    }

    var moveToTrashActionTitle: String {
        if isApplePhotosLibrary {
            return skipInPlaceHideConfirm
                ? TroveL10n.t("term.hide_from_trove_immediate", fallback: "从 Trove 隐藏")
                : TroveL10n.t("term.hide_from_trove", fallback: "从 Trove 隐藏…")
        }
        if libraryKind == .inPlaceFolder {
            return skipInPlaceHideConfirm
                ? TroveL10n.t("term.hide_from_trove_immediate", fallback: "从 Trove 隐藏")
                : TroveL10n.t("term.hide_or_trash", fallback: "隐藏或移到废纸篓…")
        }
        return TroveL10n.t("term.move_to_trash", fallback: "移到废纸篓")
    }

    var moveToSystemTrashActionTitle: String {
        TroveL10n.t("term.move_to_system_trash_ellipsis", fallback: "移至 macOS 系统废纸篓…")
    }

    var canMoveInPlaceToSystemTrash: Bool {
        libraryKind == .inPlaceFolder && !isApplePhotosLibrary
    }

    var restoreFromTrashActionTitle: String {
        libraryKind == .inPlaceFolder
            ? TroveL10n.t("term.restore_hidden", fallback: "还原已隐藏素材")
            : TroveL10n.t("term.restore_trash", fallback: "从废纸篓还原")
    }

    func effectiveFolderColor(folderId: String, fallback: String?) -> String? {
        if let custom = customFolderColors[folderId], !custom.isEmpty {
            return custom
        }
        return fallback
    }

    func setCustomFolderColor(_ hex: String?, for folderId: String) {
        let clean = hex?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if clean.isEmpty {
            customFolderColors.removeValue(forKey: folderId)
        } else {
            customFolderColors[folderId] = clean
        }
        if !libraryPath.isEmpty && shouldPersistUserPreferences {
            let key = TrovePaths.libraryKey(for: URL(fileURLWithPath: libraryPath))
            TrovePaths.saveFolderColors(customFolderColors, forLibraryKey: key)
        }
    }

    func persistShelfItemIds() {
        guard !libraryPath.isEmpty, shouldPersistUserPreferences else { return }
        let key = TrovePaths.libraryKey(for: URL(fileURLWithPath: libraryPath))
        TrovePaths.saveShelfItemIds(shelfItemIds, forLibraryKey: key)
    }

    func rotationQuarters(for itemId: String) -> Int {
        ((itemRotationQuarters[itemId] ?? 0) % 4 + 4) % 4
    }

    func setRotationQuarters(_ quarters: Int, for itemId: String) {
        let norm = ((quarters % 4) + 4) % 4
        if norm == 0 {
            itemRotationQuarters.removeValue(forKey: itemId)
        } else {
            itemRotationQuarters[itemId] = norm
        }
        if !libraryPath.isEmpty && shouldPersistUserPreferences {
            let key = TrovePaths.libraryKey(for: URL(fileURLWithPath: libraryPath))
            TrovePaths.saveLightboxRotations(itemRotationQuarters, forLibraryKey: key)
        }
    }

    func openSettings(tab: SettingsTab = .general) {
        selectedSettingsTab = tab
        if !(NSApp?.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil) ?? false) {
            _ = NSApp?.sendAction(Selector(("showPreferencesWindow:")), to: nil, from: nil)
        }
        NSApp?.troveActivate()
    }

    func showToast(_ message: String) {
        let lower = message.lowercased()
        let autoUndo = canUndo && (
            message.contains("⌘Z")
                || message.contains("已归档")
                || message.contains("已删除")
                || message.contains("已更新")
                || message.contains("已移入")
                || message.contains("已移出")
                || message.contains("已移动")
                || message.contains("已隐藏")
                || message.contains("已还原")
                || message.contains("已添加标签")
                || message.contains("已移除标签")
                || message.contains("已重命名")
                || message.contains("已评分")
                || message.contains("已合并")
                || lower.contains("archived")
                || lower.contains("filed")
                || lower.contains("deleted")
                || lower.contains("updated")
                || lower.contains("moved")
                || lower.contains("removed")
                || lower.contains("hidden")
                || lower.contains("restored")
                || lower.contains("tagged")
                || lower.contains("renamed")
                || lower.contains("rated")
                || lower.contains("merged")
        )
        let sev: ToastSeverity = (message.contains("失败") || message.contains("拒绝") || message.contains("冲突")
            || lower.contains("error") || lower.contains("failed") || lower.contains("denied") || lower.contains("conflict"))
            ? .warning : .info
        showToast(message, severity: sev, undoable: autoUndo)
    }

    func showToast(
        _ message: String,
        severity: ToastSeverity = .info,
        undoable: Bool = false,
        onUndo: (@MainActor () -> Void)? = nil,
        viewActionTitle: String? = nil,
        onView: (@MainActor () -> Void)? = nil
    ) {
        let resolvedUndo: (@MainActor () -> Void)? = {
            if let onUndo { return onUndo }
            if undoable {
                return { @MainActor [weak self] in
                    self?.undoLast()
                }
            }
            return nil
        }()
        toastHud.enqueueToast(
            message,
            severity: severity,
            showsUndo: undoable && (onUndo != nil || isWritable),
            viewActionTitle: viewActionTitle,
            onUndo: resolvedUndo,
            onView: onView
        )
    }

    func dismissToast(id: UUID) {
        toastHud.dismissToast(id: id)
    }

    func dismissAllToasts() {
        toastHud.dismissAllToasts()
    }

    func setToastHoverPaused(_ paused: Bool) {
        toastHud.setToastHoverPaused(paused)
    }

    // MARK: - Navigation & Scope Metadata

    func scopeDisplayTitle(_ target: SidebarScope) -> String {
        switch target {
        case .all: return TroveL10n.t("scope.all", fallback: "全部素材")
        case .inbox: return TroveL10n.t("scope.inbox", fallback: "收件箱")
        case .unfiled: return TroveL10n.t("scope.unfiled", fallback: "未分类")
        case .untagged: return TroveL10n.t("scope.untagged", fallback: "无标签")
        case .missing: return TroveL10n.t("scope.missing", fallback: "缺失文件")
        case .cloudOnly: return TroveL10n.t("scope.cloud_only", fallback: "仅在 iCloud")
        case .trash: return trashScopeTitle
        case .triagePick: return TroveL10n.t("scope.pick", fallback: "精选")
        case .triageReject: return TroveL10n.t("scope.reject", fallback: "淘汰")
        case .stacks: return TroveL10n.t("scope.stacks", fallback: "叠放组")
        case .people: return TroveL10n.t("scope.people", fallback: "人物")
        case .moodboards: return TroveL10n.t("scope.moodboards", fallback: "情绪板")
        case .folder(let id):
            return summary.folderById[id]?.name ?? TroveL10n.t("scope.folder_fallback", fallback: "文件夹")
        case .smartFolder(let id):
            return smartFolders.first(where: { $0.id == id })?.name ?? TroveL10n.t("scope.smart_folder_fallback", fallback: "智能文件夹")
        case .tag(let name):
            return "#\(name)"
        case .person(let name):
            return name
        case .format(let key):
            return formatCounts.first(where: { $0.key == key })?.label ?? key.uppercased()
        case .ext(let ext):
            return ext.uppercased()
        case .domain(let d):
            return d.displayName
        }
    }

    /// Returns ancestor folder IDs from root down to parent (excluding `folderId` itself) for breadcrumbs and sidebar auto-reveal.
    func ancestorFolderIds(for folderId: String) -> [String] {
        var chain: [String] = []
        var visited = Set<String>([folderId])
        var cur = summary.folderParentById[folderId]
        while let parent = cur, visited.insert(parent).inserted {
            chain.append(parent)
            cur = summary.folderParentById[parent]
        }
        return chain.reversed()
    }

    /// Returns a clickable hierarchical breadcrumb trail for nested scopes (folders, tags, people, smart folders, domains/formats).
    /// Returns an empty array on top-level root views (`.all`, `.people`, `.moodboards`, etc.) to keep Day-0 and root chrome calm.
    func activeBreadcrumbTrail() -> [ScopeBreadcrumbItem] {
        guard libHandle != nil else { return [] }
        let allRoot = ScopeBreadcrumbItem(
            id: "root.all",
            title: TroveL10n.t("scope.all", fallback: "全部素材"),
            sfSymbol: "square.grid.2x2",
            targetScope: .all,
            isCurrent: false
        )
        switch scope {
        case .folder(let fid):
            let ancestors = ancestorFolderIds(for: fid)
            var trail: [ScopeBreadcrumbItem] = [allRoot]
            for aid in ancestors {
                if let af = summary.folderById[aid] {
                    trail.append(ScopeBreadcrumbItem(
                        id: "folder.\(aid)",
                        title: af.name,
                        sfSymbol: af.isPhysicalFS ? "folder" : "folder.fill",
                        targetScope: .folder(aid),
                        isCurrent: false
                    ))
                }
            }
            let leaf = summary.folderById[fid]
            trail.append(ScopeBreadcrumbItem(
                id: "folder.\(fid)",
                title: leaf?.name ?? TroveL10n.t("scope.folder_fallback", fallback: "文件夹"),
                sfSymbol: (leaf?.isPhysicalFS == true) ? "folder" : "folder.fill",
                targetScope: .folder(fid),
                isCurrent: true
            ))
            return trail
        case .person(let name):
            return [
                ScopeBreadcrumbItem(
                    id: "root.people",
                    title: TroveL10n.t("scope.people", fallback: "人物"),
                    sfSymbol: "person.2",
                    targetScope: .people,
                    isCurrent: false
                ),
                ScopeBreadcrumbItem(
                    id: "person.\(name)",
                    title: name,
                    sfSymbol: "person.crop.circle",
                    targetScope: .person(name),
                    isCurrent: true
                ),
            ]
        case .tag(let name):
            return [
                allRoot,
                ScopeBreadcrumbItem(
                    id: "tag.\(name)",
                    title: "#\(name)",
                    sfSymbol: "tag",
                    targetScope: .tag(name),
                    isCurrent: true
                ),
            ]
        case .smartFolder(let id):
            return [
                allRoot,
                ScopeBreadcrumbItem(
                    id: "smart.\(id)",
                    title: scopeDisplayTitle(.smartFolder(id)),
                    sfSymbol: "sparkles.rectangle.stack",
                    targetScope: .smartFolder(id),
                    isCurrent: true
                ),
            ]
        default:
            return []
        }
    }

    var currentScopeTitle: String {
        scopeDisplayTitle(scope)
    }

    var formattedMatchedTotal: String {
        let base = TroveFormat.count(matchedTotal)
        if isSemanticInputActive && searchDSL.isSemanticResultTruncated {
            return "\(base)+"
        }
        return base
    }

    var currentScopeSubtitle: String {
        guard libHandle != nil else {
            return TroveL10n.t("scope.subtitle.empty", fallback: "打开或拖入资源库开始浏览")
        }
        switch scope {
        case .people:
            let catalog = visiblePeopleCatalog
            return TroveL10n.f(
                "scope.subtitle.people_fmt",
                fallback: "%@ 位人物 · %@ 张人脸",
                TroveFormat.count(catalog.count(.all)),
                TroveFormat.count(catalog.faceCount)
            )
        case .person(let name):
            if let person = visiblePeopleCatalog.person(named: name) {
                if isFaceGrid { return PeopleText.faces(person.n) }
                return TroveL10n.f(
                    "scope.subtitle.person_stats",
                    fallback: "%@ 项 · %@ 张人脸 · %@",
                    formattedMatchedTotal,
                    TroveFormat.count(person.n),
                    TroveFormat.bytesU64(matchedBytes)
                )
            }
            return TroveL10n.f(
                "scope.subtitle.stats",
                fallback: "%@ 项 · %@",
                formattedMatchedTotal,
                TroveFormat.bytesU64(matchedBytes)
            )
        case .moodboards:
            let boardCount = extendedMeta.doc.moodboards.count
            let activeBoard = activeMoodboardId.flatMap { bid in
                extendedMeta.doc.moodboards.first(where: { $0.id == bid })
            } ?? extendedMeta.doc.moodboards.first
            if let activeBoard {
                return TroveL10n.f(
                    "scope.subtitle.moodboards_active",
                    fallback: "%lld 个画板 · 当前 %lld 项元素",
                    boardCount,
                    activeBoard.items.count
                )
            }
            return TroveL10n.f(
                "scope.subtitle.moodboards_count",
                fallback: "%lld 个画板",
                boardCount
            )
        default:
            return TroveL10n.f(
                "scope.subtitle.stats",
                fallback: "%@ 项 · %@",
                formattedMatchedTotal,
                TroveFormat.bytesU64(matchedBytes)
            )
        }
    }

    var currentScopeSymbol: String {
        switch scope {
        case .all: return "square.grid.2x2"
        case .inbox: return "tray.and.arrow.down"
        case .unfiled: return "tray"
        case .untagged: return "tag.slash"
        case .missing: return "exclamationmark.triangle"
        case .cloudOnly: return "icloud.and.arrow.down"
        case .trash: return trashScopeSymbol
        case .triagePick: return "checkmark.circle"
        case .triageReject: return "xmark.circle"
        case .stacks: return "square.stack.3d.up"
        case .people: return "person.2"
        case .moodboards: return "rectangle.3.group"
        case .folder: return "folder.fill"
        case .smartFolder: return "sparkles.rectangle.stack"
        case .tag: return "tag"
        case .person: return "person.crop.circle"
        case .format(let key): return TroveFormat.sfSymbol(forFormatKey: key)
        case .ext(let e): return TroveFormat.sfSymbol(forExt: e)
        case .domain(let d): return d.sfSymbol
        }
    }

    /// Effective layout mode byte (`0..=7`) honoring active Workspace Lens without breaking persisted `WallLayoutMode` `0..=3`.
    var effectiveLayoutModeRaw: UInt8 {
        if lensState.resolvedLens == .listTable {
            return WallLayoutMode.list.rawValue
        }
        if let overrideCode = lensState.resolvedLens.layoutModeOverrideCode(videoDisplayMode: videoLensState.displayMode) {
            return overrideCode
        }
        return layoutMode.rawValue
    }

    /// Effective `TroveLayoutParamsV3.lens_flags` byte (`bit 0 = collapse_compounds`, `bit 1 = expand_font_family`).
    var effectiveLayoutLensFlags: UInt8 {
        lensState.layoutLensFlags(collapseCompounds: displayOptions.collapseCompounds)
    }

    private func forwardChanges<T: ObservableObject>(from child: T) {
        child.objectWillChange
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
            .store(in: &cancellables)
    }

    func setWorkspaceLens(_ lens: WorkspaceLens) {
        let prevResolved = lensState.resolvedLens
        lensState.setLens(lens, for: scope, fallbackLayoutMode: layoutMode)
        releaseLensCachesIfExited(from: prevResolved, to: lensState.resolvedLens)
        if lens == .listTable && layoutMode != .list {
            displayOptions.layoutMode = .list
            saveDisplayOptionsIfAllowed()
        } else if lens != .listTable && lens != .autoAdaptive && layoutMode == .list {
            displayOptions.layoutMode = .masonry
            saveDisplayOptionsIfAllowed()
        }
        pendingScrollAnchor = captureActiveScrollAnchor()
        if !isRestoringNavigationSnapshot {
            recordNavigationStateSnapshot(captureScrollAnchor: true)
        }
        let fontFilterChanged = fontLensState.hasActiveFontFilters && (prevResolved == .fontTryoutWall || lensState.resolvedLens == .fontTryoutWall)
        let videoFilterChanged = videoLensState.isAnyFilterActive && (prevResolved == .videoWall || lensState.resolvedLens == .videoWall)
        if fontFilterChanged || videoFilterChanged {
            runQueryAndLayout()
        } else {
            recomputeLayoutOnly()
        }
    }

    // MARK: - Practical Collector Closed-Loop Actions

    var currentVaultLibraryKey: String? {
        if !extendedMeta.currentLibraryKey.isEmpty {
            return extendedMeta.currentLibraryKey
        }
        if !libraryPath.isEmpty {
            return TrovePaths.libraryKey(for: URL(fileURLWithPath: libraryPath))
        }
        return nil
    }

    func isFolderHiddenInLockedVault(_ folderId: String) -> Bool {
        let hidden = privacyVault.hiddenFolderIds(folderTree: folderTree, libraryKey: currentVaultLibraryKey)
        return !hidden.isEmpty && hidden.contains(folderId)
    }

    func isItemHiddenInLockedVault(itemIdx: UInt32) -> Bool {
        let hidden = privacyVault.hiddenFolderIds(folderTree: folderTree, libraryKey: currentVaultLibraryKey)
        guard !hidden.isEmpty, let brief = libHandle?.itemBrief(itemIdx: itemIdx) else { return false }
        return brief.folders.contains(where: { hidden.contains($0) })
    }

    func isItemHiddenInLockedVault(itemId: String) -> Bool {
        guard let idx = itemIndex(forItemId: itemId) else { return false }
        return isItemHiddenInLockedVault(itemIdx: idx)
    }

    func vaultExclusionQueryClause(hiddenIds: Set<String>? = nil) -> String {
        let hidden = hiddenIds ?? privacyVault.hiddenFolderIds(folderTree: folderTree, libraryKey: currentVaultLibraryKey)
        guard !hidden.isEmpty else { return "" }
        return hidden.sorted()
            .map { "-folder:\(Self.quoteQueryValue($0))" }
            .joined(separator: " ")
    }

    func showLockedVaultBlockedToast() {
        showToast(
            TroveL10n.t("privacy.vault.sidebar.locked_header", fallback: "私密空间（已锁定）")
                + " · "
                + TroveL10n.t("privacy.vault.toolbar.unlock_hint", fallback: "使用触控 ID 解锁私密空间"),
            severity: .warning
        )
    }

    func handlePrivacyVaultStateChanged() {
        cancelPendingSearch()
        searchDSL.semanticExclusionCacheKey = ""
        semanticExcludedIds.removeAll()
        workbench.lastComparison = nil
        visualRecipe.clear()
        peopleWorkspace.invalidateVisibility()
        if case .person(let name) = scope, visiblePeopleCatalog.person(named: name) == nil {
            navigateToPeopleOverview()
        }
        let hidden = privacyVault.hiddenFolderIds(folderTree: folderTree, libraryKey: currentVaultLibraryKey)
        if !hidden.isEmpty {
            if let reference = semanticReferenceItemIdx, isItemHiddenInLockedVault(itemIdx: reference) {
                semanticReferenceItemIdx = nil
                activeWhitelistIds = nil
                semanticScoreById.removeAll()
                semanticEngine.lastMatchedTimestampById.removeAll()
                restorePreSimilaritySortIfNeeded()
            }
            if case .folder(let fid) = scope, hidden.contains(fid) {
                scope = .all
                clearSelection()
                navigation.capture(currentNavigationEntry())
            }
            navigation.reconcile { query in
                if case .folder(let id) = query.scope { return !hidden.contains(id) }
                if case .person(let name) = query.scope, visiblePeopleCatalog.person(named: name) == nil { return false }
                if let id = query.referenceID { return !isItemHiddenInLockedVault(itemId: id) }
                return true
            }
            updateNavFlags()

            // Always strip any locked vault items from active selection regardless of current scope
            // (.all, .tag, search, .person, .folder, etc.) so Inspector / batch actions never leak them.
            if !selectionState.selectedItemIndices.isEmpty, let lib = libHandle {
                let remaining = selectionState.selectedItemIndices.filter { idx in
                    !(lib.itemBrief(itemIdx: idx)?.folders.contains(where: { hidden.contains($0) }) ?? false)
                }
                if remaining.count != selectionState.selectedItemIndices.count {
                    if remaining.isEmpty {
                        clearSelection()
                    } else {
                        let nextPrimary: UInt32? = {
                            if let p = selectionState.primarySelectedIndex, remaining.contains(p) {
                                return p
                            }
                            return remaining.min()
                        }()
                        setSelection(remaining, primary: nextPrimary)
                    }
                    listView?.syncState()
                }
            }

            // Completely stop & clear AmbientAudioEngine if its loaded item belongs to a locked vault folder.
            if let playingId = AmbientAudioEngine.shared.currentAssetId,
               !playingId.isEmpty,
               isItemHiddenInLockedVault(itemId: playingId)
            {
                AmbientAudioEngine.shared.stop()
            }

            // Prune locked vault items from Shelf tray so thumbnails / export / drag-out never leak.
            if !shelfItemIds.isEmpty {
                let keptShelf = shelfItemIds.filter { !isItemHiddenInLockedVault(itemId: $0) }
                if keptShelf.count != shelfItemIds.count {
                    shelfItemIds = keptShelf
                }
            }

            if let lbIdx = lightboxItemIdx,
               let brief = libHandle?.itemBrief(itemIdx: lbIdx),
               brief.folders.contains(where: { hidden.contains($0) })
            {
                lightboxItemIdx = nil
                highlightReel.stop()
            }
            if let cmpIndices = compareItemIndices,
               cmpIndices.contains(where: { idx in
                   libHandle?.itemBrief(itemIdx: idx)?.folders.contains(where: { hidden.contains($0) }) == true
               })
            {
                compareItemIndices = nil
            }
            if let srvIndices = surveyItemIndices,
               srvIndices.contains(where: { idx in
                   libHandle?.itemBrief(itemIdx: idx)?.folders.contains(where: { hidden.contains($0) }) == true
               })
            {
                surveyItemIndices = nil
            }
            if let peek = contactPeekTarget,
               peek.itemIdx >= 0,
               let brief = libHandle?.itemBrief(itemIdx: UInt32(peek.itemIdx)),
               brief.folders.contains(where: { hidden.contains($0) })
            {
                contactPeekTarget = nil
            }

            // Also clear any Detached Stage (Lightbox / Compare) indices belonging to locked vault folders.
            let wm = WorkspaceWindowManager.shared
            if wm.activeAppState === self {
                if let detachedLb = wm.detachedLightboxItemIdx,
                   let brief = libHandle?.itemBrief(itemIdx: detachedLb),
                   brief.folders.contains(where: { hidden.contains($0) })
                {
                    wm.detachedLightboxItemIdx = nil
                }
                if let detachedCmp = wm.detachedCompareIndices {
                    let visibleCmp = detachedCmp.filter { idx in
                        !(libHandle?.itemBrief(itemIdx: idx)?.folders.contains(where: { hidden.contains($0) }) ?? false)
                    }
                    if visibleCmp.count != detachedCmp.count {
                        wm.detachedCompareIndices = visibleCmp.isEmpty ? nil : visibleCmp
                    }
                }
            }
        }
        // Apply the new visibility synchronously before waiting for semantic work.
        runQueryAndLayout()
        if !scope.isNonWallScope { refreshActiveSemanticSearch() }
        loadPrimaryInspector(immediate: true)
        if scope == .people {
            objectWillChange.send()
        }
    }

    func toggleFolderInVault(_ folderId: String) {
        let cleanId = folderId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanId.isEmpty else { return }
        guard guardWritableForLibraryMutation() else { return }

        let libKey = currentVaultLibraryKey
        let currentlyInVault = privacyVault.vaultFolderIds(forLibraryKey: libKey).contains(cleanId)
        if currentlyInVault && !privacyVault.isVaultUnlocked(forLibraryKey: libKey) {
            Task { @MainActor [weak self] in
                guard let self else { return }
                let (ok, errMsg) = await self.privacyVault.authenticateAndUnlock(
                    reason: TroveL10n.t("privacy.vault.auth_remove_reason", fallback: "验证身份以将文件夹移出私密空间"),
                    libraryKey: self.currentVaultLibraryKey
                )
                guard ok else {
                    if let errMsg, !errMsg.isEmpty {
                        self.showToast(errMsg, severity: .warning)
                    }
                    return
                }
                self.commitFolderVaultChange(cleanId, inVault: false)
            }
            return
        }
        commitFolderVaultChange(cleanId, inVault: !currentlyInVault)
    }

    private func commitFolderVaultChange(_ folderId: String, inVault: Bool) {
        let ok = privacyVault.setFolderInVault(
            folderId,
            inVault: inVault,
            lib: libHandle,
            libraryKey: currentVaultLibraryKey,
            isReadOnly: !isWritable
        )
        guard ok else {
            showToast(readOnlyReasonMessage, severity: .warning)
            return
        }
        if inVault {
            if libraryKind != .eagleLegacy {
                setFolderPrivacy(
                    folderId: folderId,
                    aiIndexingAllowed: false,
                    mcpVisible: false,
                    cloudAiAllowed: false
                )
            }
            showToast(TroveL10n.t("privacy.vault.toast.added", fallback: "已设为私密空间（同步关闭 AI 索引与 MCP 可见性）"))
        } else {
            showToast(TroveL10n.t("privacy.vault.toast.removed", fallback: "已将文件夹移出私密空间"))
        }
    }

    func startHighlightReelForCurrentScope() {
        guard let lib = libHandle, let qh = queryHandle else {
            showToast(TroveL10n.t("video.reel.empty_toast", fallback: "当前视图的视频尚无时间标记，在灯箱按 M 添加标记后即可高光连播"))
            return
        }
        let scanCap = min(qh.total, 2500)
        var videoItems: [(itemIdx: Int, itemId: String, title: String, duration: Double)] = []
        videoItems.reserveCapacity(min(scanCap, 500))
        for pos in 0..<scanCap {
            guard let idx = qh.itemIdx(at: pos),
                  let brief = lib.itemBrief(itemIdx: idx),
                  brief.isDeleted != true,
                  brief.missing != true
            else { continue }
            guard AssetTaxonomy.videoExts.contains(AssetTaxonomy.normalizeExt(brief.ext)) else { continue }
            videoItems.append((
                itemIdx: Int(idx),
                itemId: brief.id,
                title: brief.name,
                duration: brief.duration ?? 0
            ))
            if videoItems.count >= 500 {
                break
            }
        }
        let entries = HighlightReelState.buildQueue(
            from: videoItems,
            lib: lib,
            libraryKey: extendedMeta.currentLibraryKey
        )
        guard let first = entries.first else {
            showToast(TroveL10n.t("video.reel.empty_toast", fallback: "当前视图的视频尚无时间标记，在灯箱按 M 添加标记后即可高光连播"))
            return
        }
        highlightReel.start(entries: entries, startAt: 0)
        openLightbox(itemIdx: UInt32(first.itemIdx))
        showToast(TroveL10n.f("video.reel.started_toast", fallback: "已开启高光连播（共 %d 个标记片段）", entries.count))
    }

    func stopHighlightReel() {
        highlightReel.stop()
    }

    func toggleOrRerollVideoShuffle() {
        watchSortOverride = nil
        var next = UInt64.random(in: 1...UInt64.max)
        if next == videoShuffleSeed {
            next &+= 0x9E37_79B9_7F4A_7C15
            if next == 0 { next = 1 }
        }
        videoShuffleSeed = next
        runQueryAndLayout()
        showToast(TroveL10n.t("video.shuffle.rerolled", fallback: "已随机重排视频列表"))
    }

    func clearVideoShuffle() {
        guard videoShuffleSeed != nil else { return }
        videoShuffleSeed = nil
        runQueryAndLayout()
    }

    func openVideoContactPeek(itemIdx: Int) {
        guard itemIdx >= 0,
              let lib = libHandle,
              let brief = lib.itemBrief(itemIdx: UInt32(itemIdx))
        else { return }
        if isItemHiddenInLockedVault(itemIdx: UInt32(itemIdx)) {
            showLockedVaultBlockedToast()
            return
        }
        let path = lib.originalPath(itemIdx: UInt32(itemIdx)) ?? ""
        contactPeekTarget = VideoContactPeekTarget(
            id: "\(itemIdx):\(brief.id)",
            itemIdx: itemIdx,
            itemId: brief.id,
            title: brief.name,
            filePath: path,
            duration: brief.duration ?? 0,
            width: Int((brief.width ?? 0).rounded()),
            height: Int((brief.height ?? 0).rounded())
        )
    }

    @discardableResult
    func distillHighlightSubclip(
        sourceItemIdx: Int,
        trimmedURL: URL,
        markOriginalReject: Bool
    ) async -> Bool {
        let stdTrim = trimmedURL.standardizedFileURL.path
        let tmpRoot = FileManager.default.temporaryDirectory.standardizedFileURL.path
        let stateRoot = TrovePaths.stateRoot().standardizedFileURL.path
        defer {
            if stdTrim.hasPrefix(tmpRoot) || stdTrim.hasPrefix(stateRoot)
                || stdTrim.hasPrefix("/tmp/") || stdTrim.hasPrefix("/private/var/folders/")
            {
                try? FileManager.default.removeItem(at: trimmedURL)
            }
        }
        guard guardWritableForLibraryMutation() else { return false }
        guard let lib = libHandle, sourceItemIdx >= 0 else { return false }

        let srcIdx = UInt32(sourceItemIdx)
        let srcBrief = lib.itemBrief(itemIdx: srcIdx)
        let srcDetail = lib.itemDetailDict(itemIdx: srcIdx)
        let srcId = srcBrief?.id ?? ""
        let srcTags = srcBrief?.tags ?? []
        let srcFolders = srcBrief?.folders ?? []
        let srcStar = max(0, min(5, srcBrief?.star ?? 0))
        let srcAnnotation = ((srcDetail?["annotation"] as? String) ?? srcBrief?.annotation ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let summary = await importController.importURLs(
            [trimmedURL],
            appState: self,
            targetFolderId: srcFolders.first,
            preserveFolderStructure: false,
            autoTags: srcTags,
            skipDuplicates: false,
            showToastOnComplete: false
        )
        guard libHandle === lib else { return false }
        guard summary.imported > 0, let newId = summary.importedIds.first, !newId.isEmpty else {
            let err = summary.errors.first ?? TroveL10n.t("video.distill.import_failed", fallback: "高光片段入库失败")
            showToast(err, severity: .error)
            return false
        }

        var inheritSpec: [String: Any] = [:]
        if srcStar > 0 {
            inheritSpec["star"] = srcStar
        }
        if !srcAnnotation.isEmpty {
            inheritSpec["annotation"] = srcAnnotation
        }
        if srcFolders.count > 1 {
            inheritSpec["addFolders"] = Array(srcFolders.dropFirst())
        }
        if !inheritSpec.isEmpty {
            _ = await updateItemsAsync(ids: [newId], spec: inheritSpec, successToast: nil)
        }

        if !srcId.isEmpty && libraryKind != .eagleLegacy {
            let jdir = journalDir
            let wq = writeQueue
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                wq.async {
                    _ = lib.runAction(
                        name: "asset.link",
                        params: [
                            "src_id": newId,
                            "dst_id": srcId,
                            "link_kind": "derived_from",
                        ],
                        dryRun: false,
                        journalDir: jdir
                    )
                    cont.resume()
                }
            }
        }

        if markOriginalReject && !srcId.isEmpty {
            extendedMeta.setTriage(.reject, for: [srcId])
        }

        runQueryAndLayout()
        loadPrimaryInspector()

        if markOriginalReject {
            showToast(TroveL10n.t("video.distill.success_reject", fallback: "已提纯高光片段入库并标原片为淘汰（原文件已保留）"))
        } else {
            showToast(TroveL10n.t("video.distill.success_keep", fallback: "已提纯高光片段入库并继承标签、评分与笔记"))
        }
        return true
    }
}
