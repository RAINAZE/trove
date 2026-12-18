import Combine
import Foundation

/// Decoupled modal Sheet, Popover, Quick Jump, Rename/New-Folder Draft, and In-Place Confirmation router.
/// Held as a `let` constant by `AppState` so sheet presentation toggles and draft text edits
/// only re-render the sheet router and active modal without triggering workspace-wide rebuilds.
@MainActor
final class SheetRouterStore: ObservableObject {
    @Published var showSetupWizard: LibrarySetupWizardMode? = nil
    @Published var wizardInitialImportURLs: [URL] = []
    @Published var wizardInitialMountURL: URL? = nil
    @Published var showCreateVirtualSheetKind: VirtualPayloadKind? = nil
    @Published var showApplePhotosImportSheet: Bool = false

    // A close and reopen can share a render pass. Each activation needs a fresh field editor.
    var quickJumpItemID: String?
    private(set) var quickJumpGeneration: UInt64 = 0
    @Published var showQuickJump: Bool = false {
        didSet {
            if showQuickJump && !oldValue { quickJumpGeneration &+= 1 }
            if !showQuickJump {
                quickJumpItemID = nil
                if quickJumpLaunchMode != .standard { quickJumpLaunchMode = .standard }
            }
        }
    }
    @Published var quickJumpLaunchMode: QuickJumpLaunchMode = .standard
    @Published var showShortcutCheatSheet: Bool = false
    @Published var showViewOptions: Bool = false
    @Published var showVisualTrailsDrawer: Bool = false

    @Published var showTagOntologySheet: Bool = false
    @Published var showSmartRulesSheet: Bool = false
    @Published var showAIStudioSheet: Bool = false
    @Published var activeBatchSheet: BatchSheetRoute? = nil
    @Published var aiStudioTab: AppState.AIStudioTab = .overview
    @Published var selectedSettingsTab: SettingsTab = .general

    @Published var showNewFolderSheet: Bool = false
    @Published var newFolderParentId: String? = nil
    @Published var newFolderNameDraft: String = ""

    @Published var renameTargetItemIdx: UInt32? = nil
    @Published var renameItemDraft: String = ""
    @Published var renameItemAlsoRenameDiskFile: Bool = false

    @Published var renameFolderId: String? = nil
    @Published var renameFolderDraft: String = ""

    @Published var pendingInPlaceDeleteItems: [InPlaceDeleteItem] = []
    @Published var isPerformingInPlaceSystemTrash: Bool = false
    @Published var inPlaceDeleteErrorMessage: String? = nil
    @Published var pendingInPlaceIngestDestination: PendingInPlaceIngestDestination? = nil

    @Published var contactPeekTarget: AppState.VideoContactPeekTarget? = nil
}
