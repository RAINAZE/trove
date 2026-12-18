import AppKit
import SwiftUI

private enum BatchAnnotationMode: String, CaseIterable, Identifiable, Hashable {
    case append
    case overwrite

    var id: String { rawValue }

    var label: String {
        switch self {
        case .append: return TroveL10n.t("inspector.s2.batch_note.mode_append", fallback: "追加")
        case .overwrite: return TroveL10n.t("inspector.s2.batch_note.mode_overwrite", fallback: "覆盖")
        }
    }
}

struct InspectorView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var inspector: InspectorState
    @ObservedObject private var selectionState: SelectionState
    @ObservedObject private var searchDSL: SearchDSLStore
    @ObservedObject private var cloudSync: CloudSyncStore
    @ObservedObject private var cloudHydration: ICloudHydrationManager
    @ObservedObject private var toastHud: ToastHudStore
    @ObservedObject private var extendedMeta: ExtendedMetadataStore
    @ObservedObject private var metadataClipboard = InspectorMetadataClipboard.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("trove.inspector.focusMode") private var focusModeRaw: String = InspectorFocusMode.all.rawValue

    private var focusMode: InspectorFocusMode {
        InspectorFocusMode(rawValue: focusModeRaw) ?? .all
    }

    init(appState: AppState, inspector: InspectorState) {
        self.appState = appState
        self.inspector = inspector
        self._selectionState = ObservedObject(wrappedValue: appState.selectionState)
        self._searchDSL = ObservedObject(wrappedValue: appState.searchDSL)
        self._cloudSync = ObservedObject(wrappedValue: appState.cloudSync)
        self._cloudHydration = ObservedObject(wrappedValue: appState.cloudHydration)
        self._toastHud = ObservedObject(wrappedValue: appState.toastHud)
        self._extendedMeta = ObservedObject(wrappedValue: appState.extendedMeta)
    }

    @ViewState private var copiedHex: String?
    @ViewState private var copiedHexClearTask: Task<Void, Never>?
    @ViewState private var isPreviewHovered: Bool = false
    @ViewState private var isMoreMenuHovered: Bool = false
    @ViewState private var isAddFolderHovered: Bool = false
    @ViewState private var knnRecs: [KNNRecommendation] = []
    @ViewState private var knnTargetIdx: UInt32?
    @ViewState private var isLoadingKNN: Bool = false
    @ViewState private var knnEmptyAfterRun: Bool = false
    @ViewState private var knnTask: Task<Void, Never>?
    @ViewState private var singleOCRTask: Task<Void, Never>?
    @ViewState private var batchMetricsTask: Task<Void, Never>?
    @ViewState private var batchAnnotationDraft: String = ""
    @ViewState private var batchAnnotationMode: BatchAnnotationMode = .append
    @ViewState private var expandedAIPromptMeta: ItemAIMetaInfo? = nil
    @ViewState private var cachedBatchMetrics: SelectionSummary?
    @ViewState private var batchMetricsProgress = 0
    @ViewState private var batchMetricsError: String?
    @ViewState private var lastSubmittedURLKey: String? = nil
    @ViewState private var isCommittingURL: Bool = false
    @ViewState private var showVisualRadarPopover: Bool = false
    @ViewState private var selectedExtendedMeta: WallCardExtendedMeta? = nil
    @ViewState private var selectedExtendedMetaItemId: String = ""
    @ViewState private var selectedC2PAInfo: AssetC2PAInfo? = nil
    @ViewState private var selectedC2PAItemId: String = ""
    @ViewState private var pendingClearBatchAnnotationsCount: Int? = nil
    @ViewState private var showMetadataPastePopover: Bool = false
    @ViewState private var isEditingInlineTitle: Bool = false
    @ViewState private var inlineTitleDraft: String = ""
    @ViewState private var inlineTitleItemIdx: UInt32? = nil

    private var animationsEnabled: Bool {
        appState.displayOptions.enableAnimations
    }

    var body: some View {
        applyInspectorColumnWidth(
            to: ScrollView {
                inspectorBodyContent
            }
            .environment(\.troveShouldPersistPreferences, appState.shouldPersistUserPreferences)
            .troveGlassPanel(edge: .trailing)
        )
        .sheet(item: Binding(
            get: { expandedAIPromptMeta.map { ExpandedPromptWrapper(meta: $0) } },
            set: { if $0 == nil { expandedAIPromptMeta = nil } }
        )) { wrapper in
            AIGCFullPromptSheet(aiMeta: wrapper.meta, appState: appState) {
                expandedAIPromptMeta = nil
            }
        }
        .confirmationDialog(
            TroveL10n.f("inspector.s2.batch_note.clear_alert.title", fallback: "确认清空已选 %lld 项素材的全部注释？", pendingClearBatchAnnotationsCount ?? 0),
            isPresented: Binding(
                get: { pendingClearBatchAnnotationsCount != nil },
                set: { if !$0 { pendingClearBatchAnnotationsCount = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button(TroveL10n.t("inspector.s2.batch_note.clear_alert.confirm", fallback: "确认清空"), role: .destructive) {
                pendingClearBatchAnnotationsCount = nil
                batchAnnotationDraft = ""
                Task { @MainActor in
                    _ = await appState.batchUpdateAnnotation("")
                }
            }
            Button(TroveL10n.t("inspector.s2.common.cancel", fallback: "取消"), role: .cancel) {
                pendingClearBatchAnnotationsCount = nil
            }
        } message: {
            Text(TroveL10n.f(
                "inspector.s2.batch_note.clear_alert.message",
                fallback: "此操作将移除这 %lld 项现有的注释文本（可用 ⌘Z 撤销）。",
                pendingClearBatchAnnotationsCount ?? 0
            ))
        }
        .onAppear {
            if selectionState.selectedItemIndices.count > 1 {
                refreshBatchMetricsCache(debounce: false)
            } else {
                appState.ensureInspectorPreviewLoadedIfNeeded()
            }
        }
        .task(id: "\(inspector.selectedItemIdx.map(String.init) ?? "")|\(appState.libraryPath)|\(appState.libHandle?.rev ?? 0)") {
            guard selectionState.selectedItemIndices.count <= 1,
                  let idx = inspector.selectedItemIdx ?? selectionState.primarySelectedIndex,
                  let lib = appState.libHandle
            else {
                selectedExtendedMeta = nil
                selectedExtendedMetaItemId = ""
                selectedC2PAInfo = nil
                selectedC2PAItemId = ""
                return
            }
            let fetched: (id: String, meta: WallCardExtendedMeta?, c2pa: AssetC2PAInfo?) = await Task.detached(priority: .utility) {
                let iid = lib.itemId(itemIdx: idx) ?? ""
                let slab = lib.itemsCardExtendedMetaSlab(
                    itemIndices: [idx],
                    fieldsMask: CardMetaSlabMask.sparseRAMMask
                )
                let c2pa = iid.isEmpty ? nil : lib.getC2PA(assetId: iid)
                return (iid, slab.first ?? nil, c2pa)
            }.value
            guard !Task.isCancelled else { return }
            selectedExtendedMetaItemId = fetched.id
            selectedExtendedMeta = fetched.meta
            selectedC2PAItemId = fetched.id
            selectedC2PAInfo = fetched.c2pa
        }
        .troveOnChange(of: selectionState.selectedItemIndices) { _, nextSel in
            batchAnnotationDraft = ""
            cachedBatchMetrics = nil
            lastSubmittedURLKey = nil
            showVisualRadarPopover = false
            clearCopiedHex()
            resetIntelligenceTasks()
            if nextSel.count > 1 {
                refreshBatchMetricsCache(debounce: true)
            } else {
                clearBatchMetricsCache()
            }
        }
        .troveOnChange(of: selectionState.primarySelectedIndex) { _, _ in
            lastSubmittedURLKey = nil
            clearCopiedHex()
            resetIntelligenceTasks()
        }
        .troveOnChange(of: appState.libraryPath) { _, _ in
            clearBatchMetricsCache()
            if selectionState.selectedItemIndices.count > 1 { refreshBatchMetricsCache() }
        }
        .troveOnChange(of: appState.privacyVault.stateRevision) { _, _ in
            cachedBatchMetrics = nil
            if selectionState.selectedItemIndices.count > 1 { refreshBatchMetricsCache() }
        }
        .troveOnChange(of: appState.layoutRevision) { _, _ in
            if selectionState.selectedItemIndices.count > 1, cachedBatchMetrics?.revision != appState.libHandle?.rev {
                refreshBatchMetricsCache(debounce: true)
            }
        }
        .troveOnChange(of: appState.extendedMeta.revision) { _, _ in
            if selectionState.selectedItemIndices.count > 1 {
                refreshBatchMetricsCache(debounce: true)
            }
        }
        .troveOnChange(of: inspector.urlDraft) { _, nextDraft in
            let trimmed = nextDraft.trimmingCharacters(in: .whitespacesAndNewlines)
            if let key = lastSubmittedURLKey, !key.hasSuffix("|\(trimmed)") {
                lastSubmittedURLKey = nil
            }
        }
        .onDisappear {
            batchMetricsTask?.cancel()
            batchMetricsTask = nil
            clearCopiedHex()
            resetIntelligenceTasks()
        }
    }

    @ViewBuilder
    private func applyInspectorColumnWidth<V: View>(to view: V) -> some View {
        if #available(macOS 14.0, *) {
            view.inspectorColumnWidth(
                min: TroveGlassTokens.inspectorMinWidth,
                ideal: appState.workbench.inspectorWidth ?? TroveGlassTokens.inspectorIdealWidth,
                max: TroveGlassTokens.inspectorMaxWidth
            )
            .onGeometryChange(for: CGFloat.self) { $0.size.width.rounded() } action: { width in
                if width >= TroveGlassTokens.inspectorMinWidth { appState.workbench.inspectorWidth = min(width, TroveGlassTokens.inspectorMaxWidth) }
            }
        } else {
            view
        }
    }

    private func closeLightboxIfOpenForNavigation() {
        if appState.lightboxItemIdx != nil {
            appState.closeLightbox()
        }
    }

    private func commitURLDraftIfNeeded(savedURL: String, itemId: String) {
        guard appState.isWritable, !itemId.isEmpty else { return }
        // Guard against stale focus-loss callbacks firing after selection already switched to another item.
        guard (inspector.selectedDetail?["id"] as? String) == itemId else { return }
        let trimmed = inspector.urlDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != savedURL else { return }
        let dedupKey = "\(itemId)|\(trimmed)"
        guard lastSubmittedURLKey != dedupKey, !isCommittingURL else { return }
        lastSubmittedURLKey = dedupKey
        isCommittingURL = true
        let val = inspector.urlDraft
        Task { @MainActor in
            defer { isCommittingURL = false }
            _ = await appState.updateItemURL(itemId: itemId, url: val)
        }
    }

    private func clearBatchMetricsCache() {
        batchMetricsTask?.cancel()
        batchMetricsTask = nil
        cachedBatchMetrics = nil
        batchMetricsError = nil
        batchMetricsProgress = 0
    }

    private func refreshBatchMetricsCache(debounce: Bool = true, reorder: Bool = false) {
        batchMetricsTask?.cancel()
        let selection = selectionState.selectedItemIndices
        guard selection.count > 1, let lib = appState.libHandle else {
            clearBatchMetricsCache()
            return
        }
        batchMetricsError = nil
        batchMetricsProgress = 0
        batchMetricsTask = Task { @MainActor in
            if debounce { try? await Task.sleep(nanoseconds: 80_000_000) }
            guard !Task.isCancelled, lib === appState.libHandle else { return }
            let hidden = appState.privacyVault.hiddenFolderIds(
                folderTree: appState.folderTree, libraryKey: appState.currentVaultLibraryKey
            )
            do {
                let data = try await SelectionSummary.read(
                    lib: lib, selection: selection, hidden: hidden,
                    triage: extendedMeta.allTriageFlagsRaw,
                    residency: appState.supportsCloudHydration ? cloudSync.cloudItemResidencyById : [:],
                    folderNames: appState.summary.folderById.mapValues(\.name),
                    previous: reorder ? nil : cachedBatchMetrics
                ) { n in
                    if !Task.isCancelled { batchMetricsProgress = n }
                }
                guard !Task.isCancelled, lib === appState.libHandle,
                      selectionState.selectedItemIndices == selection else { return }
                guard data.revision == lib.rev else {
                    refreshBatchMetricsCache()
                    return
                }
                cachedBatchMetrics = data
            } catch {
                guard !Task.isCancelled, lib === appState.libHandle else { return }
                batchMetricsError = error.localizedDescription
                cachedBatchMetrics = nil
            }
            batchMetricsTask = nil
        }
    }

    private func clearCopiedHex() {
        copiedHexClearTask?.cancel()
        copiedHexClearTask = nil
        copiedHex = nil
    }

    private func markCopiedHex(_ value: String) {
        copiedHexClearTask?.cancel()
        troveWithAnimation(enabled: animationsEnabled, reduceMotion: reduceMotion, TroveMotion.subtleState) {
            copiedHex = value
        }
        copiedHexClearTask = Task {
            try? await Task.sleep(nanoseconds: 2_400_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                troveWithAnimation(enabled: animationsEnabled, reduceMotion: reduceMotion, TroveMotion.subtleState) {
                    if copiedHex == value {
                        copiedHex = nil
                    }
                }
            }
        }
    }

    private func resetIntelligenceTasks() {
        knnTask?.cancel()
        knnTask = nil
        knnRecs = []
        knnTargetIdx = nil
        isLoadingKNN = false
        knnEmptyAfterRun = false
        singleOCRTask?.cancel()
        singleOCRTask = nil
    }

    @ViewBuilder
    var inspectorBodyContent: some View {
        VStack(alignment: .leading, spacing: 15) {
            if appState.libHandle == nil {
                emptyLibraryOverview
            } else if appState.isPeopleCanvas {
                PeopleInspector(appState: appState, store: appState.peopleWorkspace, engine: appState.faceEngine)
            } else if selectionState.selectedItemIndices.count > 1 {
                batchInspectorView
            } else if let detail = inspector.selectedDetail,
                      let idx = inspector.selectedItemIdx ?? selectionState.primarySelectedIndex
            {
                singleItemInspector(detail: detail, itemIdx: idx)
            } else {
                InspectorScopeOverview(appState: appState)
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.vertical, 14)
    }

    private func runKNN(for itemIdx: UInt32) {
        knnTask?.cancel()
        knnTargetIdx = itemIdx
        knnRecs = []
        knnEmptyAfterRun = false
        isLoadingKNN = true
        knnTask = Task {
            let recs = await appState.vision.knnRecommendations(for: itemIdx, appState: appState)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard appState.primarySelectedIndex == itemIdx else { return }
                knnTargetIdx = itemIdx
                knnRecs = recs
                knnEmptyAfterRun = recs.isEmpty
                isLoadingKNN = false
            }
        }
    }

    private func runSingleOCR(for itemIdx: UInt32) {
        singleOCRTask?.cancel()
        singleOCRTask = Task { @MainActor in
            let text = await appState.vision.recognizeSingleItemOCR(
                itemIdx: Int(itemIdx),
                appState: appState
            )
            guard !Task.isCancelled, appState.primarySelectedIndex == itemIdx else { return }
            if text == "" {
                appState.showToast(TroveL10n.t("inspector.s2.ocr.no_text", fallback: "未检测到图片文字"))
            }
        }
    }

    // MARK: - Empty State

    private var emptyLibraryOverview: some View {
        VStack(spacing: 10) {
            Image(systemName: "sidebar.trailing")
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(.secondary)
                .symbolRenderingMode(.hierarchical)
            Text(TroveL10n.t("inspector.s2.empty_lib.title", fallback: "无打开的资源库"))
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
            Text(TroveL10n.t("inspector.s2.empty_lib.desc", fallback: "打开资源库后可在此查看统计与编辑素材属性。"))
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Button(TroveL10n.t("menu.open_library", fallback: "打开资源库…")) {
                appState.openLibraryPanel()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 36)
        .frame(maxWidth: .infinity)
    }

    // MARK: - 1 Selected: Native macOS 26 Frameless DAM Inspector

    @ViewBuilder
    private func singleItemInspector(detail: [String: Any], itemIdx: UInt32) -> some View {
        let iid = (detail["id"] as? String) ?? ""
        let rawExt = (detail["ext"] as? String) ?? ""
        let normExt = AssetTaxonomy.normalizeExt(rawExt)
        let name = (detail["name"] as? String) ?? ""
        let domain = TroveLibraryHandle.parseDomain(from: detail, fallbackExt: rawExt)
        let traits = TroveLibraryHandle.parseTraits(from: detail)
        let compoundKind = TroveLibraryHandle.parseCompoundKind(from: detail)
        let members = TroveLibraryHandle.parseMembers(from: detail)
        let domainMeta = TroveLibraryHandle.parseDomainMeta(from: detail)
        let origPath = inspector.selectedOriginalPath
        let detailPrivacy = appState.itemPrivacyFlags(from: detail)
        let hasOCR = (appState.extendedMeta.ocrCache[iid]?.isEmpty == false)
        let isInLightboxStage = (appState.lightboxItemIdx == itemIdx)
            || (WorkspaceWindowManager.shared.detachedLightboxItemIdx == itemIdx)
        let activeFocus = focusMode
        let showTechSections = (activeFocus != .essential)
        let showFullSections = (activeFocus == .all)

        let parsedPayload = TroveLibraryHandle.parsePayload(from: detail)
        inspectorFocusAndClipboardBar(detail: detail, itemId: iid)
        if !appState.searchText.isEmpty || appState.isSemanticOrSimilarityActive
            || appState.filters.peopleQuery != nil || appState.filters.person != nil {
            SemanticEvidenceRow(app: appState, index: itemIdx, id: iid)
        }

        previewAndIdentitySection(
            detail: detail, itemIdx: itemIdx, privacy: detailPrivacy,
            traits: traits, parsedPayload: parsedPayload
        )

        InspectorPhase1OutboundBar(
            appState: appState,
            itemIdx: itemIdx,
            itemId: iid,
            itemName: name,
            normExt: normExt,
            domain: domain,
            compoundKind: compoundKind,
            members: members,
            domainMeta: domainMeta,
            originalPath: origPath
        )

        if activeFocus == .colorAndTech {
            colorSections(detail: detail, itemIdx: itemIdx)
        }

        TroveGlassDivider()
        ratingAndTriageSection(
            star: detail["star"] as? Int ?? 0,
            triage: extendedMeta.triageFlag(for: iid),
            itemID: iid
        )

        TroveGlassDivider()
        tagsAndFoldersSection(detail: detail, iid: iid)

        TroveGlassDivider()
        annotationSection(detail: detail)

        if showFullSections {
            colorSections(detail: detail, itemIdx: itemIdx)
        }

        if !members.isEmpty || compoundKind != .none {
            TroveGlassDivider()
            compoundMembersSection(parentId: iid, kind: compoundKind, members: members)
        }

        if domain == .typography || AssetTaxonomy.fontExts.contains(normExt)
            || domainMeta?.fontFamily != nil || domainMeta?.fontLicense != nil
            || (domainMeta?.fontCjkMask ?? 0) != 0
        {
            TroveGlassDivider()
            InspectorFontMetadataSection(
                itemId: iid,
                originalPath: origPath,
                domainMeta: domainMeta,
                traits: traits,
                memberCount: members.count,
                animationsEnabled: animationsEnabled
            )
        }

        if AssetTaxonomy.designExts.contains(normExt)
            || traits.contains(.multiArtboard)
            || traits.contains(.cmykPrint)
            || traits.contains(.pixelArt)
            || traits.contains(.tileable)
            || domainMeta?.psdLayerCount != nil
            || !(domainMeta?.exrChannels.isEmpty ?? true)
        {
            TroveGlassDivider()
            InspectorDesignSourceSection(
                appState: appState,
                itemIdx: itemIdx,
                itemId: iid,
                normExt: normExt,
                originalPath: origPath,
                domainMeta: domainMeta,
                traits: traits,
                animationsEnabled: animationsEnabled
            )
        }

        if domain == .audioSound
            || AssetTaxonomy.audioExts.contains(normExt)
            || compoundKind == .audioStems
            || domainMeta?.audioBpm != nil
            || domainMeta?.audioKey != nil
            || domainMeta?.audioLufs != nil
            || domainMeta?.audioUcsCat != nil
        {
            TroveGlassDivider()
            InspectorAudioMetadataSection(
                appState: appState,
                itemIdx: itemIdx,
                itemId: iid,
                itemName: name,
                originalPath: origPath,
                compoundKind: compoundKind,
                members: members,
                domainMeta: domainMeta,
                traits: traits,
                animationsEnabled: animationsEnabled,
                isInLightboxStage: isInLightboxStage
            )
        }

        if domain == .motionVideo
            || AssetTaxonomy.videoExts.contains(normExt)
            || compoundKind == .imageSequence
            || compoundKind == .livePhoto
            || traits.contains(.imageSequence)
            || traits.contains(.livePhoto)
            || traits.contains(.vfxOverlay)
            || traits.contains(.logColorSpace)
            || traits.contains(.interactiveMotion)
        {
            TroveGlassDivider()
            InspectorMotionMetadataSection(
                appState: appState,
                itemIdx: itemIdx,
                itemId: iid,
                normExt: normExt,
                originalPath: origPath,
                detail: detail,
                domainMeta: domainMeta,
                compoundKind: compoundKind,
                members: members,
                traits: traits,
                animationsEnabled: animationsEnabled,
                isInLightboxStage: isInLightboxStage
            )
        }

        if domain == .spatial3d
            || AssetTaxonomy.model3dExts.contains(normExt)
            || compoundKind == .pbrMaterialSet
            || compoundKind == .model3dBundle
            || traits.contains(.scene3D)
            || traits.contains(.pbrMaterial)
            || traits.contains(.hdri360)
            || traits.contains(.gaussianSplat)
            || domainMeta?.meshTriangles != nil
            || (domainMeta?.pbrSlotsMask ?? 0) != 0
        {
            TroveGlassDivider()
            InspectorSpatial3DSection(
                appState: appState,
                itemIdx: itemIdx,
                normExt: normExt,
                compoundKind: compoundKind,
                domainMeta: domainMeta,
                traits: traits,
                animationsEnabled: animationsEnabled,
                isInLightboxStage: isInLightboxStage
            )
        }

        let parsedLinks = TroveLibraryHandle.parseLinks(from: detail)
        let isPureNonWorkflowVirtual = (parsedPayload != nil && parsedPayload?.typedKind != .comfyWorkflow)

        if !isPureNonWorkflowVirtual && (
            domain == .creativeAi
            || AssetTaxonomy.creativeToolExts.contains(normExt)
            || traits.contains(.lut3D)
            || traits.contains(.aigcModel)
            || traits.contains(.brushPack)
            || traits.contains(.workflowGraph)
            || traits.contains(.shaderLive)
            || domainMeta?.aigcArch != nil
        ) {
            TroveGlassDivider()
            InspectorCreativeToolsSection(
                appState: appState,
                itemIdx: itemIdx,
                itemId: iid,
                normExt: normExt,
                originalPath: origPath,
                domainMeta: domainMeta,
                traits: traits,
                animationsEnabled: animationsEnabled,
                isInLightboxStage: isInLightboxStage
            )
        }

        let hasTextDocContent = (domainMeta?.codeLang?.isEmpty == false)
            || ((domainMeta?.pageCount ?? 0) > 0)
            || !(parsedPayload?.promptVariables.isEmpty ?? true)

        if showTechSections && hasTextDocContent {
            TroveGlassDivider()
            InspectorTextDocAndLinksSection(
                appState: appState,
                itemIdx: itemIdx,
                itemId: iid,
                domainMeta: domainMeta,
                payload: parsedPayload,
                links: parsedLinks,
                traits: traits,
                animationsEnabled: animationsEnabled
            )
        }

        if showFullSections && (domain == .webArchive
            || AssetTaxonomy.webArchiveExts.contains(normExt)
            || compoundKind == .archiveContainer
            || traits.contains(.archiveInspectable)
            || traits.contains(.webBookmark)
            || traits.contains(.sandboxActive))
        {
            TroveGlassDivider()
            InspectorWebArchiveSection(
                appState: appState,
                itemIdx: itemIdx,
                itemId: iid,
                normExt: normExt,
                detail: detail,
                domainMeta: domainMeta,
                traits: traits,
                animationsEnabled: animationsEnabled
            )
        }

        if showTechSections, let payload = parsedPayload {
            TroveGlassDivider()
            virtualPayloadSummarySection(itemIdx: itemIdx, itemId: iid, payload: payload)
        }

        TroveGlassDivider()
        metadataSection(detail: detail, itemIdx: itemIdx)

        if showTechSections, let exif = TroveLibraryHandle.parseExif(from: detail), !exif.isEmpty {
            TroveGlassDivider()
            exifMetadataSection(exif: exif)
        }

        let activeSlabMeta: WallCardExtendedMeta? = (selectedExtendedMetaItemId == iid) ? selectedExtendedMeta : nil
        let hasC2PAProvenance = traits.contains(.hasC2PA)
            || (domainMeta?.hasC2PA == true)
            || ((detail["hasC2PA"] as? Bool) == true)
            || ((detail["has_c2pa"] as? Bool) == true)
            || (activeSlabMeta?.c2pa != nil)

        let parsedAIMeta = TroveLibraryHandle.parseAIMeta(from: detail)
        if showTechSections, let aiMeta = parsedAIMeta, !aiMeta.isEmpty {
            TroveGlassDivider()
            aiMetadataSection(aiMeta: aiMeta, hasC2PA: hasC2PAProvenance)
        }

        if showFullSections {
            InspectorC2PAProvenanceSection(
                appState: appState,
                itemId: iid,
                hintHasC2PA: hasC2PAProvenance,
                slabSummary: activeSlabMeta?.c2pa,
                preloadedC2PA: selectedC2PAInfo,
                preloadedItemId: selectedC2PAItemId,
                animationsEnabled: animationsEnabled
            )

            TroveGlassDivider()
            InspectorRevisionChainSection(
                appState: appState,
                itemId: iid,
                itemName: name,
                masterPath: origPath,
                slabRevisionCount: activeSlabMeta?.revisionCount,
                animationsEnabled: animationsEnabled
            )

            TroveGlassDivider()
            InspectorAssetLineageSection(
                appState: appState,
                itemId: iid,
                normExt: normExt,
                links: parsedLinks,
                slabLinkCount: activeSlabMeta?.linkCount,
                hasAIMeta: !(parsedAIMeta?.isEmpty ?? true),
                animationsEnabled: animationsEnabled
            )

            TroveGlassDivider()
            InspectorUniversalAppearancesSection(
                appState: appState,
                itemId: iid,
                normExt: normExt,
                hasC2PAHint: hasC2PAProvenance,
                animationsEnabled: animationsEnabled
            )

            TroveGlassDivider()
            InspectorIntelligenceSection(
                appState: appState,
                faceEngine: appState.faceEngine,
                aiModels: appState.aiModels,
                semanticEngine: appState.semanticEngine,
                vision: appState.vision,
                itemIdx: itemIdx,
                iid: iid,
                hasOCR: hasOCR,
                knnRecs: $knnRecs,
                knnTargetIdx: knnTargetIdx,
                isLoadingKNN: isLoadingKNN,
                knnEmptyAfterRun: knnEmptyAfterRun,
                onRunKNN: { runKNN(for: itemIdx) },
                onRunSingleOCR: { runSingleOCR(for: itemIdx) }
            )

            TroveGlassDivider()
            InspectorVisualRadarSection(
                appState: appState,
                itemIdx: itemIdx,
                aiAllowed: detailPrivacy.aiIndexingAllowed
            ) { weights in
                closeLightboxIfOpenForNavigation()
                appState.findVisualRadarSimilar(itemIdx: itemIdx, weights: weights)
            }
        }

        if showTechSections {
            TroveGlassDivider()
            InspectorSmartCullingAndVLMCard(
                appState: appState,
                smartCulling: SmartCullingEngine.shared,
                localVLM: LocalVLMHub.shared,
                itemIdx: itemIdx,
                itemId: iid,
                aiAllowed: detailPrivacy.aiIndexingAllowed,
                extendedMeta: activeSlabMeta
            )
        }
    }

    @ViewBuilder
    private func colorSections(detail: [String: Any], itemIdx: UInt32) -> some View {
        if let image = inspector.selectedImage {
            TroveGlassDivider()
            InspectorHistogramView(image: image)
        }
        if let palettes = detail["palettes"] as? [[String: Any]], !palettes.isEmpty {
            TroveGlassDivider()
            palettesSection(pals: palettes, itemIdx: itemIdx)
        }
    }

    private func inspectorFocusAndClipboardBar(detail: [String: Any], itemId iid: String) -> some View {
        let selection = Binding(
            get: { focusMode },
            set: { focusModeRaw = $0.rawValue }
        )
        return HStack(spacing: 6) {
            ViewThatFits(in: .horizontal) {
                TroveGlassSegmentedControl(
                    options: InspectorFocusMode.allCases,
                    selection: selection,
                    title: { $0.label },
                    compact: true,
                    darkStage: false,
                    equalWidth: false,
                    animationsEnabled: animationsEnabled
                )
                .fixedSize()
                Picker(TroveL10n.t("inspector.focus.label", fallback: "检查器模式"), selection: selection) {
                    ForEach(InspectorFocusMode.allCases) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .controlSize(.small)
            }
            .help(TroveL10n.t("inspector.focus.help", fallback: "切换检查器信息密度：精简 / 色彩技术 / 完整"))

            Spacer(minLength: 0)
            if !iid.isEmpty {
                TroveGlassIconButton(
                    systemImage: "doc.on.clipboard",
                    size: 24,
                    iconSize: 11
                ) {
                    let tri = appState.extendedMeta.triageFlag(for: iid)
                    metadataClipboard.capture(from: detail, triage: tri)
                    appState.showToast(
                        TroveL10n.t("inspector.meta_copy.done_toast", fallback: "已复制元数据（标签、评分、审片、文件夹与注释）")
                    )
                }
                .help(TroveL10n.t("inspector.meta_copy.help", fallback: "复制当前素材元数据，可选择性粘贴到其他素材"))
                .accessibilityLabel(TroveL10n.t("inspector.meta_copy.a11y", fallback: "复制元数据"))
            }
            metadataPasteButton(targetCount: 1)
        }
    }

    @ViewBuilder
    private func metadataPasteButton(targetCount: Int) -> some View {
        if let snap = metadataClipboard.snapshot {
            TroveGlassIconButton(
                systemImage: "clipboard.fill",
                size: 24,
                iconSize: 11,
                isActive: showMetadataPastePopover,
                isDisabled: !appState.isWritable
            ) {
                showMetadataPastePopover.toggle()
            }
            .help(
                appState.isWritable
                    ? TroveL10n.f("inspector.meta_paste.help", fallback: "粘贴来自「%@」的元数据…", snap.sourceName)
                    : appState.readOnlyReasonMessage
            )
            .accessibilityLabel(TroveL10n.t("inspector.meta_paste.a11y", fallback: "粘贴元数据"))
            .popover(isPresented: $showMetadataPastePopover, arrowEdge: .leading) {
                InspectorMetadataPastePopover(
                    appState: appState,
                    snapshot: snap,
                    targetCount: targetCount
                ) {
                    showMetadataPastePopover = false
                }
            }
        }
    }

    @ViewBuilder
    private func previewAndIdentitySection(
        detail: [String: Any], itemIdx: UInt32, privacy: ItemPrivacyFlags,
        traits: AssetTraits, parsedPayload: AssetPayloadRecord?
    ) -> some View {
        let iid = (detail["id"] as? String) ?? ""
        let name = (detail["name"] as? String) ?? TroveL10n.t("inspector.s2.untitled", fallback: "未命名")
        let ext = (detail["ext"] as? String)?.uppercased() ?? ""
        let w = (detail["width"] as? Int) ?? Int((detail["width"] as? Double) ?? 0)
        let h = (detail["height"] as? Int) ?? Int((detail["height"] as? Double) ?? 0)
        let sz = (detail["size"] as? NSNumber)?.int64Value ?? 0
        let dur = (detail["duration"] as? NSNumber)?.doubleValue ?? 0
        let inShelf = appState.shelfItemIds.contains(iid)
        let repWire = (detail["representation"] as? String) ?? ""
        let isVirtualAsset = (AssetRepresentation(wireKey: repWire) == .virtual)
            || traits.contains(.isVirtual)
            || (parsedPayload != nil && (inspector.selectedOriginalPath?.isEmpty ?? true))
        let isAlreadyInLightbox = (appState.lightboxItemIdx == itemIdx)

        let summaryText: String = {
            var parts: [String] = []
            if !ext.isEmpty { parts.append(ext) }
            if w > 0 && h > 0 { parts.append("\(w) × \(h)") }
            parts.append(TroveFormat.bytes(sz))
            if dur > 0.5 { parts.append(TroveFormat.duration(dur)) }
            return parts.joined(separator: " · ")
        }()

        let thumbShape = RoundedRectangle(cornerRadius: TroveGlassTokens.thumbRadius, style: .continuous)

        VStack(alignment: .leading, spacing: 10) {
            ZStack(alignment: .bottomTrailing) {
                Group {
                    if let img = inspector.selectedImage {
                        Image(nsImage: img)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                    } else if let payload = parsedPayload, !payload.swatchHexColors.isEmpty {
                        // Direct rich swatch preview for virtual palette / gradient assets ([V-P1-11])
                        let swatches = Array(payload.swatchHexColors.prefix(8))
                        HStack(spacing: 4) {
                            ForEach(Array(swatches.enumerated()), id: \.offset) { _, hex in
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(TroveFormat.colorFromName(hex) ?? Color.secondary)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                                            .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.5)
                                            .allowsHitTesting(false)
                                    )
                            }
                        }
                        .padding(12)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else if let payload = parsedPayload,
                              !(payload.previewText.isEmpty && payload.bodyText.isEmpty)
                    {
                        // Direct typographic preview for virtual Prompt / Markdown / Code / Easing assets ([V-P1-11])
                        let snippet = payload.previewText.isEmpty ? payload.bodyText : payload.previewText
                        VStack(alignment: .leading, spacing: 6) {
                            Text(payload.typedKind?.displayName ?? ext)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.tertiary)
                            Text(snippet)
                                .font(payload.typedKind == .codeSnippet || payload.typedKind == .easingCurve ? .caption2.monospaced() : .caption)
                                .foregroundStyle(.primary.opacity(0.86))
                                .lineLimit(6)
                                .multilineTextAlignment(.leading)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(12)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    } else {
                        ZStack {
                            thumbShape.fill(TroveGlassTokens.recessedWellFill)
                            Image(systemName: TroveFormat.sfSymbol(forExt: ext))
                                .font(.system(size: 30, weight: .light))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 126, maxHeight: 204)
                .background(TroveGlassTokens.recessedWellFill)
                .clipShape(thumbShape)
                .overlay(
                    thumbShape
                        .strokeBorder(
                            Color.primary.opacity(isPreviewHovered ? 0.11 : 0.05),
                            lineWidth: 0.5
                        )
                        .allowsHitTesting(false)
                )

                if inspector.selectedImage != nil && !isAlreadyInLightbox {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 24, height: 24)
                        .background(Color.black.opacity(0.55), in: Circle())
                        .overlay(
                            Circle()
                                .strokeBorder(Color.white.opacity(0.22), lineWidth: 0.6)
                                .allowsHitTesting(false)
                        )
                        .padding(8)
                        .opacity(isPreviewHovered ? 1 : 0)
                        .allowsHitTesting(false)
                }
            }
            .onHover { hovering in
                isPreviewHovered = hovering
            }
            .troveMotion(TroveMotion.hover, value: isPreviewHovered, enabled: animationsEnabled)
            .onTapGesture(count: 2) {
                appState.performAssetOpenTrigger(.doubleClick, targetItemIdx: itemIdx)
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction {
                appState.performAssetOpenTrigger(.doubleClick, targetItemIdx: itemIdx)
            }
            .accessibilityLabel(TroveL10n.f("inspector.s2.preview.a11y_label", fallback: "预览图 %@", name))
            .accessibilityHint(TroveL10n.t("inspector.s2.preview.a11y_hint", fallback: "双击按设定方式打开素材"))

            VStack(alignment: .leading, spacing: 4) {
                if isEditingInlineTitle && inlineTitleItemIdx == itemIdx && appState.isWritable {
                    HStack(spacing: 6) {
                        TroveGlassTextField(
                            placeholder: TroveL10n.t("inspector.s2.rename_inline_placeholder", fallback: "输入新名称…"),
                            text: $inlineTitleDraft,
                            font: .system(size: 13, weight: .semibold),
                            autoFocusOnAppear: true,
                            paddingH: 7,
                            paddingV: 4,
                            accessibilityLabelText: TroveL10n.t("inspector.s2.rename_item_a11y", fallback: "重命名素材"),
                            onSubmit: {
                                commitInlineTitleRename(itemIdx: itemIdx, originalName: name)
                            }
                        )
                        .onExitCommand {
                            isEditingInlineTitle = false
                            inlineTitleItemIdx = nil
                        }

                        TroveGlassIconButton(
                            systemImage: "checkmark",
                            size: 22,
                            iconSize: 10.5,
                            isActive: true
                        ) {
                            commitInlineTitleRename(itemIdx: itemIdx, originalName: name)
                        }
                        .help(TroveL10n.t("inspector.s2.common.save", fallback: "保存"))
                        .accessibilityLabel(TroveL10n.t("inspector.s2.common.save", fallback: "保存"))

                        TroveGlassIconButton(
                            systemImage: "xmark",
                            size: 22,
                            iconSize: 10.5
                        ) {
                            isEditingInlineTitle = false
                            inlineTitleItemIdx = nil
                        }
                        .help(TroveL10n.t("common.cancel", fallback: "取消"))
                        .accessibilityLabel(TroveL10n.t("common.cancel", fallback: "取消"))
                    }
                } else {
                    HStack(alignment: .top, spacing: 6) {
                        Text(name)
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(.primary)
                            .textSelection(.enabled)
                            .lineLimit(2)
                            .truncationMode(.middle)
                            .fixedSize(horizontal: false, vertical: true)
                            .onTapGesture(count: 2) {
                                guard appState.isWritable else { return }
                                inlineTitleDraft = name
                                inlineTitleItemIdx = itemIdx
                                isEditingInlineTitle = true
                            }
                        Spacer(minLength: 4)
                        TroveGlassIconButton(
                            systemImage: "pencil",
                            size: 24,
                            iconSize: 10.5,
                            isDisabled: !appState.isWritable
                        ) {
                            inlineTitleDraft = name
                            inlineTitleItemIdx = itemIdx
                            isEditingInlineTitle = true
                        }
                        .help(appState.isWritable ? TroveL10n.t("inspector.s2.rename_item_tip", fallback: "重命名条目（回车确认，Esc 取消）") : appState.readOnlyReasonMessage)
                        .accessibilityLabel(TroveL10n.t("inspector.s2.rename_item_a11y", fallback: "重命名素材"))
                    }
                }

                Text(summaryText)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)

                let activeC2PA = (selectedC2PAItemId == iid) ? selectedC2PAInfo : nil
                let activeC2PASlab = (selectedExtendedMetaItemId == iid) ? selectedExtendedMeta?.c2pa : nil
                if activeC2PA?.hasC2PA == true || activeC2PASlab != nil {
                    InspectorC2PABadgePill(
                        sourceType: activeC2PA?.digitalSourceType ?? activeC2PASlab?.digitalSourceType ?? .unknown,
                        verifiedChain: activeC2PA?.verifiedChain ?? false,
                        issuer: activeC2PA?.issuer ?? activeC2PASlab?.issuer,
                        trustStatus: activeC2PA?.trustStatus
                    )
                    .equatable()
                    .padding(.top, 2)
                }

                if privacy.isProtected {
                    FlowLayout(spacing: 5, lineSpacing: 4) {
                        if privacy.noAI {
                            privacyStatusBadge(title: TroveL10n.t("inspector.s2.privacy.no_ai", fallback: "禁止 AI 索引"), icon: "nosign")
                        }
                        if privacy.noMCP {
                            privacyStatusBadge(title: TroveL10n.t("inspector.s2.privacy.no_mcp", fallback: "对 MCP 隐藏"), icon: "eye.slash")
                        }
                        if privacy.noCloudAI {
                            privacyStatusBadge(title: TroveL10n.t("inspector.s2.privacy.no_cloud_ai", fallback: "禁止云端 AI"), icon: "lock.shield")
                        }
                    }
                    .padding(.top, 2)
                    .help(TroveL10n.t("inspector.s2.privacy.help", fallback: "受所属文件夹隐私边界保护，可在侧栏文件夹右键「隐私边界」中调整"))
                }
            }

            ICloudItemResidencyCard(appState: appState, itemId: iid, itemIdx: itemIdx)

            // Balanced action bar engineered to fit cleanly at min 272pt inspector width without clipping.
            HStack(spacing: 6) {
                if !isAlreadyInLightbox {
                    InspectorHeroActionPill(itemIdx: itemIdx, title: TroveL10n.t("inspector.s2.hero.lightbox", fallback: "大图"), systemImage: "arrow.up.left.and.arrow.down.right") {
                        appState.openLightbox(itemIdx: itemIdx)
                    }
                }

                InspectorHeroActionPill(itemIdx: itemIdx, title: TroveL10n.t("inspector.s2.hero.quicklook", fallback: "预览"), systemImage: "eye", isDisabled: isVirtualAsset) {
                    appState.toggleQuickLook(itemIndices: [itemIdx])
                }
                .help(isVirtualAsset ? TroveL10n.t("virtual.materialize.help", fallback: "轻量内联资产无独立磁盘文件，可导出为实体文件") : "\(TroveL10n.termQuickLook) (⌥Space / ⌘Y)")

                InspectorHeroActionPill(itemIdx: itemIdx, title: "Finder", systemImage: "folder", isDisabled: isVirtualAsset) {
                    appState.libHandle?.revealItem(itemIdx: itemIdx)
                }
                .help(isVirtualAsset ? TroveL10n.t("virtual.materialize.help", fallback: "轻量内联资产无独立磁盘文件，可导出为实体文件") : TroveL10n.t("inspector.scope.reveal_finder", fallback: "Finder 显示"))

                Menu {
                    Button {
                        appState.toggleShelf(itemIdx: itemIdx)
                    } label: {
                        Label(
                            inShelf
                                ? TroveL10n.t("inspector.s2.menu.remove_shelf", fallback: "移出暂存架")
                                : TroveL10n.t("inspector.s2.menu.add_shelf", fallback: "加入暂存架"),
                            systemImage: inShelf ? "tray.and.arrow.up" : "tray.and.arrow.down"
                        )
                    }
                    Button {
                        appState.addItemsToMoodboard([Int(itemIdx)], boardId: appState.activeMoodboardId)
                    } label: {
                        Label(TroveL10n.t("inspector.s2.menu.add_moodboard", fallback: "加入情绪板"), systemImage: "rectangle.3.group")
                    }
                    .disabled(!appState.isWritable)
                    Button {
                        appState.togglePainterSource(itemIdx: itemIdx)
                    } label: {
                        Label(
                            appState.painterSourceItemIdx == itemIdx
                                ? TroveL10n.t("inspector.s2.menu.cancel_painter", fallback: "取消格式刷源")
                                : TroveL10n.t("inspector.s2.menu.set_painter", fallback: "设为格式刷源"),
                            systemImage: "paintbrush"
                        )
                    }
                    .disabled(!appState.isWritable && appState.painterSourceItemIdx != itemIdx)
                    Button {
                        closeLightboxIfOpenForNavigation()
                        appState.findVisualSimilar(itemIdx: itemIdx)
                    } label: {
                        Label(TroveL10n.t("inspector.s2.menu.find_visual_similar", fallback: "查找相似画面"), systemImage: "sparkles")
                    }
                    Button {
                        showVisualRadarPopover = true
                    } label: {
                        Label(TroveL10n.t("inspector.s2.menu.visual_radar", fallback: "多维视觉雷达…"), systemImage: "scope")
                    }
                    .disabled(!privacy.aiIndexingAllowed)
                    Button {
                        appState.openExportSheet()
                    } label: {
                        Label(TroveL10n.t("inspector.s2.menu.export", fallback: "导出素材…"), systemImage: "square.and.arrow.up")
                    }
                    .disabled(appState.isInPlaceOfflineReadOnly)
                    if appState.supportsCloudHydration {
                        let res = appState.cloudResidency(forItemId: iid)
                        Divider()
                        if res.isCloudOnly {
                            Button {
                                Task { @MainActor in _ = await appState.hydrateItem(id: iid) }
                            } label: {
                                Label(TroveL10n.t("icloud.action.download_original", fallback: "下载原文件"), systemImage: "icloud.and.arrow.down")
                            }
                        } else if res == .downloadedSynced && appState.supportsCloudEviction {
                            Button {
                                Task { @MainActor in _ = await appState.evictItems(ids: [iid]) }
                            } label: {
                                Label(TroveL10n.t("icloud.action.remove_download", fallback: "移除本地下载（释放空间）"), systemImage: "icloud.slash")
                            }
                        }
                    }
                    Divider()
                    if appState.scope == .trash {
                        Button {
                            appState.restoreSelectedFromTrash()
                        } label: {
                            Label(
                                appState.isInPlaceLibrary
                                    ? TroveL10n.t("inspector.s2.action.unhide", fallback: "取消隐藏")
                                    : TroveL10n.t("inspector.s2.action.restore_trash", fallback: "从废纸篓还原"),
                                systemImage: "arrow.uturn.backward"
                            )
                        }
                        .disabled(!appState.isWritable)
                    } else {
                        Button(role: .destructive) {
                            appState.moveSelectedToTrash()
                        } label: {
                            Label(
                                appState.moveToTrashActionTitle,
                                systemImage: appState.isInPlaceLibrary ? "eye.slash" : "trash"
                            )
                        }
                        .disabled(!appState.isWritable)

                        if appState.canMoveInPlaceToSystemTrash && appState.skipInPlaceHideConfirm {
                            Button(role: .destructive) {
                                appState.promptMoveSelectedToSystemTrash()
                            } label: {
                                Label(appState.moveToSystemTrashActionTitle, systemImage: "trash")
                            }
                            .disabled(!appState.isWritable)
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(isMoreMenuHovered ? Color.primary : Color.secondary)
                        .frame(width: 28, height: 24)
                        .background(
                            isMoreMenuHovered ? TroveGlassTokens.controlSurfaceHoverFill : TroveGlassTokens.controlSurfaceFill,
                            in: RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                        )
                        .contentShape(RoundedRectangle(cornerRadius: 6.5, style: .continuous))
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .onHover { isMoreMenuHovered = $0 }
                .troveMotion(TroveMotion.hover, value: isMoreMenuHovered, enabled: animationsEnabled)
                .help(TroveL10n.t("inspector.s2.menu.more_actions", fallback: "更多操作"))
                .accessibilityLabel(TroveL10n.t("inspector.s2.menu.more_actions", fallback: "更多操作"))
                .popover(isPresented: $showVisualRadarPopover, arrowEdge: .trailing) {
                    VisualRadarControlView(
                        appState: appState,
                        semanticEngine: appState.semanticEngine,
                        vision: appState.vision,
                        aiModels: appState.aiModels,
                        itemIdx: itemIdx,
                        aiAllowed: privacy.aiIndexingAllowed,
                        isPopover: true
                    ) { weights in
                        showVisualRadarPopover = false
                        closeLightboxIfOpenForNavigation()
                        appState.findVisualRadarSimilar(itemIdx: itemIdx, weights: weights)
                    }
                    .padding(12)
                    .frame(minWidth: 272, idealWidth: 292, maxWidth: 320)
                }
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
    }

    private func ratingAndTriageSection(star: Int?, triage: TriageFlag?, itemID: String? = nil) -> some View {
        let isBatch = itemID == nil
        let ratingTip = isBatch
            ? TroveL10n.t("inspector.s2.batch.rating_tip", fallback: "批量设置或清零所选素材评分")
            : TroveL10n.t("inspector.s2.rating.tip", fallback: "点按设置或清除评分")
        let triageTip = isBatch
            ? TroveL10n.t("inspector.s2.batch.triage_tip", fallback: "批量设置审片标记")
            : TroveL10n.t("inspector.s2.triage.tip", fallback: "设置审片状态 (P 精选 / X 淘汰 / U 清除)")

        return VStack(spacing: 10) {
            InspectorReviewRow(title: TroveL10n.t("inspector.s2.rating.label", fallback: "评分"), mixed: star == nil) {
                InspectorStarRow(
                    rating: star ?? 0,
                    showClearButton: true,
                    allowClearWhenZero: star == nil,
                    isDisabled: !appState.isWritable,
                    animationsEnabled: animationsEnabled
                ) { next in
                    appState.updateSelectedItems(spec: ["star": next])
                }
                .help(appState.isWritable ? ratingTip : appState.readOnlyReasonMessage)
            }
            InspectorReviewRow(title: TroveL10n.t("inspector.s2.triage.label", fallback: "审片"), mixed: triage == nil) {
                InspectorTriagePicker(
                    selection: triage,
                    isDisabled: !appState.isWritable,
                    animationsEnabled: animationsEnabled
                ) { next in
                    if let itemID {
                        appState.setTriage(next, forItemIds: [itemID])
                    } else {
                        appState.setTriageForSelection(next)
                    }
                }
                .help(appState.isWritable ? triageTip : appState.readOnlyReasonMessage)
            }
        }
    }

    @ViewBuilder
    private func tagsAndFoldersSection(detail: [String: Any], iid: String) -> some View {
        let itemTags = (detail["tags"] as? [String]) ?? []
        let folderIds = (detail["folders"] as? [String]) ?? []
        let folderIdSet = Set(folderIds)
        let stack = appState.extendedMeta.stack(containing: iid)

        InspectorDisclosureSection(
            TroveL10n.t("inspector.s2.tags.section", fallback: "标签与分类"),
            count: itemTags.count,
            animationsEnabled: animationsEnabled,
            storageKey: "tags_and_folders"
        ) {
            VStack(alignment: .leading, spacing: 10) {
                if !itemTags.isEmpty {
                    FlowLayout(spacing: 5, lineSpacing: 5) {
                        ForEach(itemTags, id: \.self) { tag in
                            InspectorTokenPill(
                                title: "#\(tag)",
                                onTap: {
                                    closeLightboxIfOpenForNavigation()
                                    appState.setScope(.tag(tag))
                                },
                                onRemove: appState.isWritable ? { appState.updateSelectedItems(spec: ["removeTags": [tag]]) } : nil
                            )
                        }
                    }
                }

                InspectorTagAutocompleteInput(
                    appState: appState,
                    text: $inspector.newTagText,
                    excludingTags: Set(itemTags),
                    placeholder: TroveL10n.t("inspector.s2.tags.placeholder", fallback: "添加标签（回车确认）…"),
                    isDisabled: !appState.isWritable,
                    helpText: appState.isWritable
                        ? TroveL10n.t("inspector.s2.tags.help", fallback: "输入标签后按回车添加（支持自动补全与逗号分隔）")
                        : appState.readOnlyReasonMessage
                ) { tagsToAdd in
                    commitTags(tagsToAdd)
                }

                let ancestors = Array(Set(itemTags.flatMap { appState.extendedMeta.ancestorTags(of: $0) })).sorted()
                let shadows = appState.extendedMeta.shadowTags(for: iid)
                if !ancestors.isEmpty || !shadows.isEmpty {
                    FlowLayout(spacing: 6, lineSpacing: 4) {
                        ForEach(ancestors, id: \.self) { anc in
                            Label(anc, systemImage: "arrow.turn.down.right")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                        ForEach(shadows, id: \.self) { sh in
                            Label(sh, systemImage: "eye.slash")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                                .help(TroveL10n.t("inspector.s2.tags.shadow_help", fallback: "仅在 Trove 中生效的私有标签"))
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(appState.isInPlaceLibrary
                            ? TroveL10n.t("inspector.s2.folders.virtual_and_dirs", fallback: "虚拟合集与目录")
                            : TroveL10n.t("inspector.s2.folders.label", fallback: "文件夹"))
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                        Spacer()
                        if !appState.writableFolders.isEmpty {
                            FolderPickerMenu(
                                folders: appState.writableFolders,
                                checkedFolderIds: folderIdSet,
                                isDisabled: !appState.isWritable
                            ) { f in
                                if folderIdSet.contains(f.id) {
                                    appState.removeSelectedFromFolder(folderId: f.id)
                                } else {
                                    appState.addSelectedToFolder(folderId: f.id)
                                }
                            } label: {
                                Image(systemName: "plus.circle")
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(isAddFolderHovered ? Color.primary : Color.secondary)
                                    .frame(width: 22, height: 22)
                                    .background(
                                        isAddFolderHovered ? TroveGlassTokens.rowHoverFill : Color.clear,
                                        in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    )
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .fixedSize()
                            .onHover { isAddFolderHovered = $0 }
                            .troveMotion(TroveMotion.hover, value: isAddFolderHovered, enabled: animationsEnabled)
                            .help(appState.isWritable
                                ? (appState.isInPlaceLibrary
                                    ? TroveL10n.t("inspector.s2.folders.toggle_virtual_tip", fallback: "归档到或移出虚拟合集")
                                    : TroveL10n.t("inspector.s2.folders.toggle_folder_tip", fallback: "归档到或移出文件夹"))
                                : appState.readOnlyReasonMessage)
                            .accessibilityLabel(TroveL10n.t("inspector.s2.folders.add_a11y", fallback: "归档到文件夹"))
                        }
                    }

                    if folderIds.isEmpty {
                        Text(TroveL10n.t("inspector.s2.folders.uncategorized", fallback: "未归类"))
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    } else {
                        FlowLayout(spacing: 5, lineSpacing: 5) {
                            ForEach(folderIds, id: \.self) { fid in
                                let folderObj = appState.flatFolders.first(where: { $0.id == fid })
                                let fname = folderObj?.name ?? fid
                                let isReadOnlyPhysicalFolder = appState.isInPlaceLibrary && (folderObj?.isPhysicalFS == true)
                                let canRemoveFromFolder = appState.isWritable && !isReadOnlyPhysicalFolder
                                InspectorTokenPill(
                                    title: fname,
                                    systemImage: isReadOnlyPhysicalFolder ? "folder" : "folder.fill",
                                    onTap: {
                                        closeLightboxIfOpenForNavigation()
                                        appState.setScope(.folder(fid))
                                    },
                                    onRemove: canRemoveFromFolder ? { appState.removeSelectedFromFolder(folderId: fid) } : nil
                                )
                            }
                        }
                    }
                }

                if let stack {
                    HStack(spacing: 6) {
                        Label(
                            TroveL10n.f("inspector.s2.stack.label", fallback: "叠放 · %@ (%lld)", stack.name, stack.memberIds.count),
                            systemImage: "square.stack.3d.up"
                        )
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        TroveGlassPillButton(
                            title: TroveL10n.t("inspector.s2.stack.ungroup", fallback: "拆散"),
                            style: .subtle,
                            isDisabled: !appState.isWritable,
                            compact: true
                        ) {
                            guard appState.isWritable else { return }
                            appState.dissolveStackContainingSelection()
                        }
                        .help(appState.isWritable ? TroveL10n.t("inspector.s2.stack.ungroup_tip", fallback: "拆散此叠放组") : appState.readOnlyReasonMessage)
                    }
                    .padding(.top, 2)
                }
            }
        }
    }

    private func commitInlineTitleRename(itemIdx: UInt32, originalName: String) {
        let trimmed = inlineTitleDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        isEditingInlineTitle = false
        inlineTitleItemIdx = nil
        guard appState.isWritable, !trimmed.isEmpty, trimmed != originalName else { return }
        appState.renameItem(itemIdx: itemIdx, newName: trimmed, renameDiskFile: false)
    }

    private func commitNewTag() {
        let parts = TroveFormat.parseTags(inspector.newTagText)
        commitTags(parts)
    }

    private func commitTags(_ parts: [String]) {
        guard appState.isWritable, !parts.isEmpty else { return }
        appState.appendTags(parts, toItemIds: appState.selectedItemIds())
        inspector.newTagText = ""
    }

    private func commitAnnotationDraft(forItemId itemId: String, saved: String) {
        guard appState.isWritable, !itemId.isEmpty else { return }
        guard (inspector.selectedDetail?["id"] as? String) == itemId else { return }
        let draft = inspector.annotationDraft
        guard draft != saved else { return }
        if var det = inspector.selectedDetail {
            det["annotation"] = draft
            inspector.selectedDetail = det
        }
        appState.updateItems(
            ids: [itemId],
            spec: ["annotation": draft],
            successToast: TroveL10n.t("inspector.s2.note.saved_toast", fallback: "已保存注释")
        )
    }

    @ViewBuilder
    private func annotationSection(detail: [String: Any]) -> some View {
        let iid = (detail["id"] as? String) ?? ""
        let saved = (detail["annotation"] as? String) ?? ""
        let isDirty = inspector.annotationDraft != saved

        InspectorDisclosureSection(
            TroveL10n.t("inspector.s2.note.section", fallback: "注释"),
            animationsEnabled: animationsEnabled,
            storageKey: "annotation"
        ) {
            if isDirty && appState.isWritable {
                HStack(spacing: 4) {
                    Button(TroveL10n.t("common.cancel", fallback: "取消")) {
                        inspector.annotationDraft = saved
                    }
                    .buttonStyle(.plain)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    TroveGlassPillButton(title: TroveL10n.t("inspector.s2.common.save", fallback: "保存"), style: .accent, compact: true) {
                        commitAnnotationDraft(forItemId: iid, saved: saved)
                    }
                    .keyboardShortcut(.return, modifiers: .command)
                }
            }
        } content: {
            VStack(alignment: .leading, spacing: 4) {
                TroveGlassTextField(
                    placeholder: TroveL10n.t("inspector.s2.note.placeholder", fallback: "添加注释…"),
                    text: $inspector.annotationDraft,
                    axis: .vertical,
                    lineLimit: 2...5,
                    font: .caption,
                    isDisabled: !appState.isWritable,
                    paddingH: 8,
                    paddingV: 6,
                    accessibilityLabelText: TroveL10n.t("inspector.s2.note.a11y", fallback: "素材注释"),
                    onFocusChanged: { focused in
                        if !focused {
                            commitAnnotationDraft(forItemId: iid, saved: saved)
                        }
                    }
                )
                .onExitCommand {
                    if inspector.annotationDraft != saved {
                        inspector.annotationDraft = saved
                    }
                }
                .help(appState.isWritable ? TroveL10n.t("inspector.s2.note.help", fallback: "编辑素材注释，⌘↩ 保存，Esc 还原") : appState.readOnlyReasonMessage)

                if isDirty && appState.isWritable {
                    Text(TroveL10n.t("inspector.s2.inline_edit_hint", fallback: "未保存 · ⌘↩ 保存 · Esc 还原"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    @ViewBuilder
    private func palettesSection(pals: [[String: Any]], itemIdx: UInt32) -> some View {
        InspectorDisclosureSection(
            TroveL10n.t("inspector.s2.palette.section", fallback: "主色调"),
            animationsEnabled: animationsEnabled,
            storageKey: "palettes"
        ) {
            if let copiedHex {
                HStack(spacing: 3) {
                    Image(systemName: "checkmark")
                        .font(.system(size: 8.5, weight: .bold))
                    Text(copiedHex)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .font(.caption2.monospaced().weight(.medium))
                .foregroundStyle(.green)
                .padding(.horizontal, 6)
                .padding(.vertical, 1.5)
                .background(Color.green.opacity(0.12), in: Capsule())
                .transition(.opacity)
            }
        } content: {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 5) {
                    ForEach(Array(pals.prefix(6).enumerated()), id: \.offset) { _, p in
                        if let arr = p["color"] as? [Any], arr.count >= 3 {
                            let r = (arr[0] as? NSNumber)?.intValue ?? 0
                            let g = (arr[1] as? NSNumber)?.intValue ?? 0
                            let b = (arr[2] as? NSNumber)?.intValue ?? 0
                            let hex = TroveFormat.hexColor(r, g, b)
                            let swatchColor = Color(
                                red: Double(r) / 255.0,
                                green: Double(g) / 255.0,
                                blue: Double(b) / 255.0
                            )
                            InspectorColorWell(
                                color: swatchColor,
                                hex: hex,
                                isCopied: copiedHex == hex,
                                onCopy: {
                                    TrovePasteboard.copy(hex)
                                    markCopiedHex(hex)
                                    appState.showToast(TroveL10n.f("inspector.s2.palette.copied_hex", fallback: "已复制色值 %@", hex))
                                },
                                onCopyFormat: { label, text in
                                    TrovePasteboard.copy(text)
                                    markCopiedHex(text)
                                    appState.showToast(TroveL10n.f("inspector.s2.palette.copied_format", fallback: "已复制 %@", label))
                                },
                                onFilterSimilar: {
                                    closeLightboxIfOpenForNavigation()
                                    appState.filters.colorHex = hex
                                    appState.showFilterBar = true
                                    appState.runQueryAndLayout()
                                },
                                onFindColorSimilar: {
                                    closeLightboxIfOpenForNavigation()
                                    appState.findColorSimilar(itemIdx: itemIdx)
                                }
                            )
                        }
                    }
                    Spacer(minLength: 0)
                }

                InspectorToneDiagnosisStrip(
                    appState: appState,
                    itemIdx: itemIdx,
                    onNavigate: { closeLightboxIfOpenForNavigation() }
                )
            }
        }
    }

    @ViewBuilder
    private func compoundMembersSection(
        parentId: String,
        kind: CompoundKind,
        members: [AssetMemberRecord]
    ) -> some View {
        let title = kind != .none
            ? kind.displayName
            : TroveL10n.t("compound.section.title", fallback: "复合资产成员")
        InspectorDisclosureSection(title, animationsEnabled: animationsEnabled, storageKey: "compound_members") {
            Text("\(members.count)")
                .font(.caption2.monospacedDigit().weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 1.5)
                .background(TroveGlassTokens.controlSurfaceFill, in: Capsule())
        } content: {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(members.prefix(12)) { member in
                    HStack(spacing: 6) {
                        Image(systemName: member.isPrimary ? "star.circle.fill" : AssetTaxonomy.sfSymbol(forExt: member.ext))
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(member.isPrimary ? Color.accentColor : Color.secondary)
                            .frame(width: 15)

                        VStack(alignment: .leading, spacing: 1) {
                            Text(member.displayFileName)
                                .font(.caption.weight(member.isPrimary ? .semibold : .regular))
                                .lineLimit(1)
                                .truncationMode(.middle)
                            HStack(spacing: 4) {
                                Text(member.role.uppercased())
                                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                if member.sizeBytes > 0 {
                                    Text("· \(TroveFormat.bytes(member.sizeBytes))")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.tertiary)
                                }
                            }
                        }

                        Spacer(minLength: 4)

                        if member.isPrimary {
                            Text(TroveL10n.t("compound.primary_badge", fallback: "主文件"))
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(Color.accentColor)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1.5)
                                .background(Color.accentColor.opacity(0.14), in: Capsule())
                        } else {
                            Button(TroveL10n.t("compound.set_primary", fallback: "设为主")) {
                                appState.setCompoundPrimaryMember(parentId: parentId, memberId: member.id)
                            }
                            .buttonStyle(.plain)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(appState.isWritable ? Color.accentColor : Color.secondary.opacity(0.5))
                            .disabled(!appState.isWritable)
                            .help(
                                appState.isWritable
                                    ? TroveL10n.t("compound.set_primary.tooltip", fallback: "将此成员设为复合资产主封面与默认检视文件")
                                    : appState.readOnlyReasonMessage
                            )
                        }
                    }
                    .padding(.vertical, 2)
                }

                if members.count > 12 {
                    Text(TroveL10n.f("compound.more_members", fallback: "以及其余 %d 个成员文件…", members.count - 12))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                HStack {
                    Spacer()
                    TroveGlassPillButton(
                        title: TroveL10n.t("compound.dissolve", fallback: "拆散为独立文件"),
                        systemImage: "rectangle.stack.badge.minus",
                        style: .destructive,
                        isDisabled: !appState.isWritable,
                        compact: true
                    ) {
                        appState.dissolveCompoundAsset(id: parentId)
                    }
                    .help(
                        appState.isWritable
                            ? TroveL10n.t("compound.dissolve.tooltip", fallback: "拆散复合包并永久豁免自动重合并（不改动磁盘文件，支持 ⌘Z 撤销）")
                            : appState.readOnlyReasonMessage
                    )
                }
                .padding(.top, 4)
            }
        }
    }

    @ViewBuilder
    private func virtualPayloadSummarySection(itemIdx: UInt32, itemId: String, payload: AssetPayloadRecord) -> some View {
        let typed = payload.typedKind
        let title = typed?.displayName ?? TroveL10n.t("virtual.section.title", fallback: "轻量内联资产")
        InspectorDisclosureSection(title, animationsEnabled: animationsEnabled, storageKey: "virtual_payload") {
            Text(TroveL10n.t("representation.virtual", fallback: "内联"))
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 1.5)
                .background(TroveGlassTokens.controlSurfaceFill, in: Capsule())
        } content: {
            VStack(alignment: .leading, spacing: 8) {
                let swatches = payload.swatchHexColors
                if !swatches.isEmpty {
                    HStack(spacing: 4) {
                        ForEach(Array(swatches.prefix(6).enumerated()), id: \.offset) { _, hex in
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(TroveFormat.colorFromName(hex) ?? Color.gray)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                                        .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.5)
                                        .allowsHitTesting(false)
                                )
                                .frame(height: 24)
                        }
                    }
                }

                let vars = payload.promptVariables
                if !vars.isEmpty {
                    FlowLayout(spacing: 4, lineSpacing: 4) {
                        ForEach(vars.prefix(8), id: \.self) { v in
                            Text("{{\(v)}}")
                                .font(.system(size: 10, design: .monospaced).weight(.medium))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.accentColor.opacity(0.14), in: Capsule())
                        }
                    }
                }

                let snippet = payload.previewText.isEmpty ? payload.bodyText : payload.previewText
                if !snippet.isEmpty {
                    Text(snippet)
                        .font(typed == .codeSnippet ? .system(.caption2, design: .monospaced) : .caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(5)
                        .textSelection(.enabled)
                }

                FlowLayout(spacing: 6, lineSpacing: 6) {
                    TroveGlassPillButton(
                        title: TroveL10n.t("stage.action.copy_output", fallback: "一键复制"),
                        systemImage: "doc.on.doc",
                        style: .subtle,
                        compact: true
                    ) {
                        let out = payload.bodyText.isEmpty ? (payload.bodyJson ?? payload.previewText) : payload.bodyText
                        TrovePasteboard.copy(out)
                        appState.showToast(TroveL10n.t("stage.toast.copied", fallback: "已复制到剪贴板"), severity: .success)
                    }

                    TroveGlassPillButton(
                        title: TroveL10n.t("virtual.materialize_btn", fallback: "导出为文件…"),
                        systemImage: "doc.badge.arrow.up",
                        style: .subtle,
                        isDisabled: appState.isInPlaceOfflineReadOnly || itemId.isEmpty,
                        compact: true
                    ) {
                        let panel = NSOpenPanel()
                        panel.canChooseDirectories = true
                        panel.canChooseFiles = false
                        panel.canCreateDirectories = true
                        panel.allowsMultipleSelection = false
                        panel.title = TroveL10n.t("virtual.materialize.panel_title", fallback: "选择将虚拟资产导出为实体文件的目标目录")
                        panel.prompt = TroveL10n.t("virtual.materialize.panel_prompt", fallback: "导出到此目录")
                        panel.begin { resp in
                            guard resp == .OK, let outDir = panel.url else { return }
                            Task { @MainActor in
                                if let res = await appState.materializeVirtualAsset(itemId: itemId, outDir: outDir) {
                                    if let firstPath = res.files.first {
                                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: firstPath)])
                                    }
                                }
                            }
                        }
                    }
                    .help(appState.isInPlaceOfflineReadOnly ? appState.readOnlyReasonMessage : TroveL10n.t("virtual.materialize.help", fallback: "将此内联虚拟资产实体化输出为磁盘文件"))
                }
            }
        }
    }

    @ViewBuilder
    private func metadataSection(detail: [String: Any], itemIdx: UInt32) -> some View {
        let ext = (detail["ext"] as? String)?.uppercased() ?? "—"
        let w = (detail["width"] as? Int) ?? Int((detail["width"] as? Double) ?? 0)
        let h = (detail["height"] as? Int) ?? Int((detail["height"] as? Double) ?? 0)
        let sz = (detail["size"] as? NSNumber)?.int64Value ?? 0
        let dur = (detail["duration"] as? NSNumber)?.doubleValue ?? 0
        let btime = (detail["btime"] as? NSNumber)?.int64Value
        let mtime = (detail["mtime"] as? NSNumber)?.int64Value
        let urlStr = (detail["url"] as? String) ?? ""
        let origPath = inspector.selectedOriginalPath ?? ""

        let iid = (detail["id"] as? String) ?? ""
        let canonicalURI: String? = {
            guard !iid.isEmpty else { return nil }
            let libId = TroveAutomationPrivacyGuard.resolvedLibraryId(for: appState)
            return TroveCanonicalURI.buildString(libraryId: libId, assetId: iid, sha256Hex: nil)
        }()
        let trimmedURL = inspector.urlDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let savedURL = urlStr.trimmingCharacters(in: .whitespacesAndNewlines)
        let urlDirty = trimmedURL != savedURL
        let openableURL: URL? = {
            guard let u = URL(string: trimmedURL),
                  let scheme = u.scheme?.lowercased(),
                  scheme == "http" || scheme == "https"
            else { return nil }
            return u
        }()

        InspectorDisclosureSection(
            TroveL10n.t("inspector.s2.info.section", fallback: "信息"),
            animationsEnabled: animationsEnabled,
            storageKey: "metadata_info"
        ) {
            if urlDirty && appState.isWritable {
                HStack(spacing: 4) {
                    Button(TroveL10n.t("common.cancel", fallback: "取消")) {
                        inspector.urlDraft = savedURL
                    }
                    .buttonStyle(.plain)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    TroveGlassPillButton(title: TroveL10n.t("inspector.s2.info.save_url", fallback: "保存链接"), style: .accent, compact: true) {
                        commitURLDraftIfNeeded(savedURL: savedURL, itemId: iid)
                    }
                }
            }
        } content: {
            VStack(spacing: 4) {
                if !origPath.isEmpty || canonicalURI != nil {
                    HStack(spacing: 6) {
                        if !origPath.isEmpty {
                            TroveGlassPillButton(
                                title: TroveL10n.t("inspector.quick_copy.path_btn", fallback: "路径"),
                                systemImage: "doc.on.doc",
                                style: .subtle,
                                fillWidth: true,
                                compact: true
                            ) {
                                TrovePasteboard.copy(origPath)
                                appState.showToast(TroveL10n.t("inspector.quick_copy.path_toast", fallback: "已复制文件路径"))
                            }
                            .help(origPath)
                        }
                        if let uri = canonicalURI {
                            TroveGlassPillButton(
                                title: "trove://",
                                systemImage: "link",
                                style: .subtle,
                                fillWidth: true,
                                compact: true
                            ) {
                                TrovePasteboard.copy(uri)
                                appState.showToast(TroveL10n.t("inspector.quick_copy.uri_toast", fallback: "已复制永久链接 (trove://)"))
                            }
                            .help(uri)
                        }
                        if w > 0 && h > 0 {
                            let specsSummary = "\(ext) · \(w)×\(h) · \(TroveFormat.bytes(sz))"
                            TroveGlassPillButton(
                                title: TroveL10n.t("inspector.quick_copy.specs_btn", fallback: "规格"),
                                systemImage: "info.circle",
                                style: .subtle,
                                compact: true
                            ) {
                                TrovePasteboard.copy(specsSummary)
                                appState.showToast(TroveL10n.t("inspector.quick_copy.specs_toast", fallback: "已复制规格摘要"))
                            }
                            .help(specsSummary)
                        }
                    }
                    .padding(.bottom, 4)
                }

                InspectorInfoRow(label: TroveL10n.t("inspector.s2.info.format", fallback: "格式"), value: ext, monospaced: true)
                if w > 0 && h > 0 {
                    let mp = Double(w * h) / 1_000_000.0
                    let dimStr = mp >= 0.5 ? String(format: "%d × %d (%.1f MP)", w, h, mp) : "\(w) × \(h)"
                    InspectorInfoRow(label: TroveL10n.t("inspector.s2.info.dimensions", fallback: "尺寸"), value: dimStr, monospaced: true)
                }
                InspectorInfoRow(label: TroveL10n.t("inspector.s2.info.size", fallback: "大小"), value: TroveFormat.bytes(sz), monospaced: true)
                if dur > 0.5 {
                    InspectorInfoRow(label: TroveL10n.t("inspector.s2.info.duration", fallback: "时长"), value: TroveFormat.duration(dur), monospaced: true)
                }
                if !origPath.isEmpty {
                    let displayPath = (origPath as NSString).abbreviatingWithTildeInPath
                    InspectorInfoRow(
                        label: TroveL10n.t("inspector.s2.info.path", fallback: "路径"),
                        value: displayPath,
                        monospaced: true,
                        copyValue: origPath
                    )
                }
                InspectorInfoRow(label: TroveL10n.t("inspector.s2.info.imported", fallback: "导入"), value: TroveFormat.dateMs(btime), monospaced: true)
                InspectorInfoRow(label: TroveL10n.t("inspector.s2.info.modified", fallback: "修改"), value: TroveFormat.dateMs(mtime), monospaced: true)
                if appState.supportsCloudHydration, !iid.isEmpty {
                    let cloudVal = appState.needsApplePhotosAuthorization
                        ? TroveL10n.t("apple_photos.inspector.auth_required", fallback: "需要「照片」访问权限")
                        : appState.cloudResidency(forItemId: iid).label
                    InspectorInfoRow(
                        label: appState.isICloudLibrary ? "iCloud" : appState.cloudProviderName,
                        value: cloudVal
                    )
                }

                HStack(alignment: .center, spacing: 6) {
                    Text(TroveL10n.t("inspector.s2.info.source", fallback: "来源"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .frame(minWidth: 44, alignment: .leading)

                    TroveGlassTextField(
                        placeholder: TroveL10n.t("inspector.s2.info.url_placeholder", fallback: "添加来源链接…"),
                        text: $inspector.urlDraft,
                        font: .caption,
                        isDisabled: !appState.isWritable,
                        paddingH: 7,
                        paddingV: 4.5,
                        accessibilityLabelText: TroveL10n.t("inspector.s2.info.url_a11y", fallback: "来源链接"),
                        onFocusChanged: { focused in
                            if !focused {
                                commitURLDraftIfNeeded(savedURL: savedURL, itemId: iid)
                            }
                        },
                        onSubmit: {
                            commitURLDraftIfNeeded(savedURL: savedURL, itemId: iid)
                        }
                    )
                    .onExitCommand {
                        if inspector.urlDraft != savedURL {
                            inspector.urlDraft = savedURL
                        }
                    }
                    .help(appState.isWritable ? TroveL10n.t("inspector.s2.info.url_help", fallback: "输入来源 URL，按回车保存，Esc 还原") : appState.readOnlyReasonMessage)

                    // Fixed 24x24 trailing slot prevents TextField width shift as URL validity changes.
                    TroveGlassIconButton(
                        systemImage: "arrow.up.right.square",
                        size: 24,
                        iconSize: 11.5,
                        isActive: openableURL != nil,
                        isDisabled: openableURL == nil
                    ) {
                        if let openableURL {
                            NSWorkspace.shared.open(openableURL)
                        }
                    }
                    .help(
                        openableURL.map { TroveL10n.f("inspector.s2.info.open_url_tip", fallback: "在默认浏览器中打开 %@", $0.absoluteString) }
                            ?? TroveL10n.t("inspector.s2.info.open_url_invalid_tip", fallback: "输入有效的 http(s) 链接后可直接打开")
                    )
                    .accessibilityLabel(TroveL10n.t("inspector.s2.info.open_url_a11y", fallback: "在默认浏览器中打开来源链接"))
                }
                .padding(.top, 4)
            }
        }
    }

    // MARK: - Privacy Badge, Camera EXIF & AI Generation Metadata Sections (M3)

    private func privacyStatusBadge(title: String, icon: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(.orange)
            Text(title)
                .font(.caption2.weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 2.5)
        .background(Color.orange.opacity(0.11), in: Capsule())
    }

    @ViewBuilder
    private func exifMetadataSection(exif: ItemExifInfo) -> some View {
        let triadParts: [String] = [
            exif.formattedFocalLength,
            exif.formattedAperture,
            exif.formattedShutter,
            exif.formattedISO,
        ].compactMap { $0 }

        InspectorDisclosureSection(
            TroveL10n.t("inspector.s2.exif.section", fallback: "相机与拍摄参数"),
            initiallyExpanded: true,
            animationsEnabled: animationsEnabled,
            storageKey: "exif_metadata"
        ) {
            VStack(alignment: .leading, spacing: 7) {
                if !triadParts.isEmpty {
                    Text(triadParts.joined(separator: " · "))
                        .font(.caption.weight(.medium).monospacedDigit())
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .textSelection(.enabled)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .troveRecessedWell(cornerRadius: TroveGlassTokens.controlRadius)
                }

                VStack(spacing: 2) {
                    if let cam = exif.camera, !cam.isEmpty {
                        InspectorClickableInfoRow(
                            label: TroveL10n.t("inspector.s2.exif.camera", fallback: "相机"),
                            value: cam,
                            tooltip: TroveL10n.f("inspector.s2.exif.filter_camera_tip", fallback: "点按按相机「%@」快速筛选", cam),
                            animationsEnabled: animationsEnabled
                        ) {
                            closeLightboxIfOpenForNavigation()
                            appState.filters.cameraFilter = cam
                            appState.showFilterBar = true
                            appState.showAdvancedFilterDrawer = true
                            appState.runQueryAndLayout()
                            appState.showToast(TroveL10n.f("inspector.s2.exif.filter_camera_toast", fallback: "已按相机「%@」筛选", cam))
                        }
                    }
                    if let lens = exif.lens, !lens.isEmpty {
                        InspectorClickableInfoRow(
                            label: TroveL10n.t("inspector.s2.exif.lens", fallback: "镜头"),
                            value: lens,
                            tooltip: TroveL10n.f("inspector.s2.exif.filter_lens_tip", fallback: "点按按镜头「%@」快速筛选", lens),
                            animationsEnabled: animationsEnabled
                        ) {
                            closeLightboxIfOpenForNavigation()
                            appState.filters.lensFilter = lens
                            appState.showFilterBar = true
                            appState.showAdvancedFilterDrawer = true
                            appState.runQueryAndLayout()
                            appState.showToast(TroveL10n.f("inspector.s2.exif.filter_lens_toast", fallback: "已按镜头「%@」筛选", lens))
                        }
                    }
                    if let fl = exif.formattedFocalLength {
                        InspectorInfoRow(label: TroveL10n.t("inspector.s2.exif.focal_length", fallback: "焦距"), value: fl, monospaced: true)
                    }
                    if let ap = exif.formattedAperture {
                        InspectorInfoRow(label: TroveL10n.t("inspector.s2.exif.aperture", fallback: "光圈"), value: ap, monospaced: true)
                    }
                    if let sh = exif.formattedShutter {
                        InspectorInfoRow(label: TroveL10n.t("inspector.s2.exif.shutter", fallback: "快门"), value: sh, monospaced: true)
                    }
                    if let iso = exif.formattedISO {
                        InspectorInfoRow(label: "ISO", value: iso, monospaced: true)
                    }
                    if let cs = exif.colorSpace, !cs.isEmpty {
                        InspectorInfoRow(label: TroveL10n.t("inspector.s2.exif.color_space", fallback: "色彩空间"), value: cs, monospaced: true)
                    }
                    if let taken = exif.takenAtMs, taken > 0 {
                        InspectorInfoRow(label: TroveL10n.t("inspector.s2.exif.taken_at", fallback: "拍摄"), value: TroveFormat.dateMs(taken), monospaced: true)
                    }
                    if let lat = exif.gpsLat, let lon = exif.gpsLon {
                        let coordStr = String(format: "%.4f, %.4f", lat, lon)
                        InspectorClickableInfoRow(
                            label: "GPS",
                            value: coordStr,
                            systemImage: "map",
                            monospaced: true,
                            tooltip: TroveL10n.t("inspector.s2.exif.gps_tip", fallback: "点按在 Apple Maps 中查看拍摄位置"),
                            animationsEnabled: animationsEnabled,
                            actionKey: String(format: "%.6f,%.6f", lat, lon)
                        ) {
                            if let url = URL(string: String(format: "https://maps.apple.com/?ll=%.6f,%.6f&q=Photo", lat, lon)) {
                                NSWorkspace.shared.open(url)
                            }
                        }
                    }
                }
            }
        }
    }

    private static func friendlyGeneratorLabel(_ raw: String) -> String {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "comfyui": return "ComfyUI"
        case "a1111": return "A1111 / Forge"
        case "flux": return "Flux"
        case "novelai": return "NovelAI"
        case "midjourney": return "Midjourney"
        default: return raw
        }
    }

    @ViewBuilder
    private var c2paProvenanceBannerSection: some View {
        InspectorDisclosureSection(
            TroveL10n.t("inspector.provenance.title", fallback: "内容凭证 (C2PA)"),
            initiallyExpanded: true,
            animationsEnabled: animationsEnabled
        ) {
            HStack(spacing: 5) {
                Image(systemName: "checkmark.seal.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(.green)
                Text("C2PA")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.green)
            }
            .padding(.horizontal, 6.5)
            .padding(.vertical, 2)
            .background(Color.green.opacity(0.14), in: Capsule())
        } content: {
            Text(TroveL10n.t("inspector.provenance.c2pa_desc", fallback: "检测到 C2PA Content Credentials 签名清单，包含来源与编辑历史凭证。"))
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private func aiMetadataSection(aiMeta: ItemAIMetaInfo, hasC2PA: Bool = false) -> some View {
        let samplerDisplay: String? = {
            switch (aiMeta.sampler, aiMeta.scheduler) {
            case (let s?, let sch?) where !s.isEmpty && !sch.isEmpty:
                return "\(s) / \(sch)"
            case (let s?, _) where !s.isEmpty:
                return s
            case (_, let sch?) where !sch.isEmpty:
                return sch
            default:
                return nil
            }
        }()

        let paramsDisplay: String? = {
            var parts: [String] = []
            if let steps = aiMeta.steps { parts.append("\(steps) steps") }
            if let cfg = aiMeta.cfgScale { parts.append(String(format: "CFG %.1f", cfg)) }
            return parts.isEmpty ? nil : parts.joined(separator: " · ")
        }()

        InspectorDisclosureSection(
            TroveL10n.t("inspector.ai.title", fallback: "AI 生成配方"),
            initiallyExpanded: true,
            animationsEnabled: animationsEnabled,
            storageKey: "ai_gen_recipe"
        ) {
            if hasC2PA {
                HStack(spacing: 3.5) {
                    Image(systemName: "checkmark.seal.fill")
                        .font(.system(size: 9.5))
                    Text("C2PA")
                        .font(.system(size: 9.5, weight: .semibold))
                }
                .foregroundStyle(.green)
                .padding(.horizontal, 6)
                .padding(.vertical, 1.5)
                .background(Color.green.opacity(0.14), in: Capsule())
                .help(TroveL10n.t("inspector.provenance.c2pa_badge_help", fallback: "包含 C2PA Content Credentials 内容来源凭证"))
            }
        } content: {
            VStack(alignment: .leading, spacing: 8) {
                VStack(spacing: 2) {
                    if let gen = aiMeta.generator, !gen.isEmpty {
                        InspectorClickableInfoRow(
                            label: TroveL10n.t("inspector.ai.generator", fallback: "生成器"),
                            value: Self.friendlyGeneratorLabel(gen),
                            tooltip: TroveL10n.f("inspector.ai.filter_generator_tip", fallback: "点按筛选全部 %@ 作品", Self.friendlyGeneratorLabel(gen)),
                            animationsEnabled: animationsEnabled,
                            actionKey: gen
                        ) {
                            closeLightboxIfOpenForNavigation()
                            appState.filters.aiGenerator = gen
                            appState.showFilterBar = true
                            appState.showAdvancedFilterDrawer = true
                            appState.runQueryAndLayout()
                        }
                    }
                    if let model = aiMeta.modelName, !model.isEmpty {
                        InspectorClickableInfoRow(
                            label: TroveL10n.t("inspector.ai.model", fallback: "模型"),
                            value: model,
                            tooltip: TroveL10n.f("inspector.ai.filter_model_tip", fallback: "点按按模型「%@」快筛", model),
                            animationsEnabled: animationsEnabled
                        ) {
                            closeLightboxIfOpenForNavigation()
                            appState.filters.aiModel = model
                            appState.showFilterBar = true
                            appState.showAdvancedFilterDrawer = true
                            appState.runQueryAndLayout()
                        }
                    }
                    if let hash = aiMeta.modelHash, !hash.isEmpty {
                        InspectorInfoRow(label: "Hash", value: hash, monospaced: true)
                    }
                    if let seed = aiMeta.seed, !seed.isEmpty {
                        InspectorClickableInfoRow(
                            label: "Seed",
                            value: seed,
                            monospaced: true,
                            tooltip: TroveL10n.f("inspector.ai.search_seed_tip", fallback: "点按搜索相同种子 %@", seed),
                            animationsEnabled: animationsEnabled
                        ) {
                            closeLightboxIfOpenForNavigation()
                            appState.searchMode = .keyword
                            appState.searchText = seed
                            appState.runQueryAndLayout()
                        }
                    }
                    if let samp = samplerDisplay {
                        InspectorInfoRow(label: TroveL10n.t("inspector.ai.sampler", fallback: "采样器"), value: samp)
                    }
                    if let prm = paramsDisplay {
                        InspectorInfoRow(label: TroveL10n.t("inspector.ai.params", fallback: "参数"), value: prm, monospaced: true)
                    }
                }

                // LoRA Chips (click to quick-filter)
                if !aiMeta.loras.isEmpty {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("LoRA (\(aiMeta.loras.count))")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                        FlowLayout(spacing: 5, lineSpacing: 5) {
                            ForEach(aiMeta.loras, id: \.self) { lora in
                                InspectorTokenPill(
                                    title: lora,
                                    systemImage: "puzzlepiece.extension",
                                    onTap: {
                                        closeLightboxIfOpenForNavigation()
                                        let base = lora.split(separator: ":").first.map(String.init) ?? lora
                                        appState.filters.aiLora = base
                                        appState.showFilterBar = true
                                        appState.showAdvancedFilterDrawer = true
                                        appState.runQueryAndLayout()
                                        appState.showToast(TroveL10n.f("inspector.s2.ai.filter_lora_toast", fallback: "已按 LoRA「%@」快筛", base))
                                    }
                                )
                                .help(TroveL10n.f("inspector.s2.ai.filter_lora_tip", fallback: "点按按 LoRA「%@」筛选", lora))
                            }
                        }
                    }
                    .padding(.top, 2)
                }

                if !aiMeta.prompt.isEmpty {
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 6) {
                            Text("Prompt")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button(TroveL10n.t("inspector.s2.ai.expand_full", fallback: "展开全文")) {
                                expandedAIPromptMeta = aiMeta
                            }
                            .buttonStyle(.plain)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)

                            InspectorCopyActionButton(title: TroveL10n.t("inspector.s2.common.copy", fallback: "复制"), systemImage: "doc.on.doc", animationsEnabled: animationsEnabled) {
                                TrovePasteboard.copy(aiMeta.prompt)
                                appState.showToast(TroveL10n.t("inspector.s2.ai.copied_prompt", fallback: "已复制 Prompt"))
                            }
                        }

                        Text(aiMeta.prompt)
                            .font(.caption2)
                            .foregroundStyle(.primary.opacity(0.88))
                            .lineLimit(8)
                            .textSelection(.enabled)
                            .padding(8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .troveRecessedWell(cornerRadius: TroveGlassTokens.controlRadius)
                    }
                }

                if !aiMeta.negativePrompt.isEmpty {
                    VStack(alignment: .leading, spacing: 5) {
                        HStack {
                            Text("Negative Prompt")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Spacer()
                            InspectorCopyActionButton(title: TroveL10n.t("inspector.s2.common.copy", fallback: "复制"), animationsEnabled: animationsEnabled) {
                                TrovePasteboard.copy(aiMeta.negativePrompt)
                                appState.showToast(TroveL10n.t("inspector.s2.ai.copied_neg_prompt", fallback: "已复制 Negative Prompt"))
                            }
                        }

                        Text(aiMeta.negativePrompt)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(5)
                            .textSelection(.enabled)
                            .padding(8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .troveRecessedWell(cornerRadius: TroveGlassTokens.controlRadius)
                    }
                }

                // ComfyUI workflow.json copy & export buttons
                if let wfJson = aiMeta.workflowJson, !wfJson.isEmpty {
                    HStack(spacing: 6) {
                        TroveGlassPillButton(
                            title: TroveL10n.t("inspector.s2.ai.copy_workflow", fallback: "复制 workflow.json"),
                            systemImage: "curlybraces",
                            style: .subtle,
                            fillWidth: true,
                            compact: true
                        ) {
                            TrovePasteboard.copy(wfJson)
                            appState.showToast(TroveL10n.t("inspector.s2.ai.copied_workflow", fallback: "已复制 ComfyUI workflow.json"))
                        }

                        TroveGlassPillButton(
                            title: TroveL10n.t("inspector.s2.common.export", fallback: "导出"),
                            systemImage: "square.and.arrow.up",
                            style: .subtle,
                            compact: true
                        ) {
                            exportComfyWorkflowJSON(wfJson)
                        }
                    }
                } else if let raw = aiMeta.rawParamsText, !raw.isEmpty {
                    TroveGlassPillButton(
                        title: TroveL10n.t("inspector.s2.ai.view_raw_params", fallback: "查看完整生成参数"),
                        systemImage: "doc.plaintext",
                        style: .subtle,
                        fillWidth: true,
                        compact: true
                    ) {
                        expandedAIPromptMeta = aiMeta
                    }
                }
            }
        }
    }

    private func exportComfyWorkflowJSON(_ jsonText: String) {
        let panel = NSSavePanel()
        panel.title = TroveL10n.t("inspector.s2.ai.export_workflow_title", fallback: "导出 ComfyUI workflow.json")
        let baseName = (inspector.selectedDetail?["name"] as? String) ?? "workflow"
        panel.nameFieldStringValue = "\(baseName)_workflow.json"
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let dst = panel.url else { return }
        do {
            try jsonText.write(to: dst, atomically: true, encoding: .utf8)
            appState.showToast(
                TroveL10n.f("inspector.s2.ai.exported_toast", fallback: "已导出 %@", dst.lastPathComponent),
                viewActionTitle: TroveL10n.t("inspector.s2.common.reveal", fallback: "定位")
            ) {
                NSWorkspace.shared.activateFileViewerSelecting([dst])
            }
        } catch {
            appState.showToast(TroveL10n.f("inspector.s2.ai.export_failed_toast", fallback: "导出失败：%@", error.localizedDescription))
        }
    }

    // MARK: - >=2 Selected: Batch Inspector 2.0 (Total Bytes, Mixed States, Union Tag Counts, Safe Append Notes)

    private var batchInspectorView: some View {
        let selCount = selectionState.selectedItemIndices.count
        let metrics = cachedBatchMetrics
        let roReason = appState.readOnlyReasonMessage
        let isAppendMode = batchAnnotationMode == .append
        let cloudOnlyIds = metrics?.cloudOnlyIds ?? []
        let downloadedIds = metrics?.downloadedIds ?? []

        return VStack(alignment: .leading, spacing: 15) {
            HStack(spacing: 6) {
                Image(systemName: "square.stack.3d.up")
                    .font(.system(size: 20, weight: .regular))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 24)

                VStack(alignment: .leading, spacing: 2) {
                    Text(TroveL10n.f("inspector.s2.batch.selected_count", fallback: "已选中 %@ 项", TroveFormat.count(selCount)))
                        .font(.system(size: 14, weight: .semibold))
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityAddTraits(.isHeader)
                    if batchMetricsTask != nil {
                        Text(TroveL10n.f("organize.progress", fallback: "正在统计 %1$lld / %2$lld", batchMetricsProgress, selCount))
                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        ProgressView(value: Double(batchMetricsProgress), total: Double(selCount))
                    } else if let metrics {
                        Text(TroveL10n.f("inspector.s2.batch.total_bytes", fallback: "总体积 %@", TroveFormat.bytes(metrics.totalBytes)))
                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        if metrics.unknownSizes > 0 {
                            Text(TroveL10n.f("organize.unknown", fallback: "另有 %lld 项大小未知", metrics.unknownSizes)).font(.caption)
                        }
                    } else if let batchMetricsError {
                        Text(batchMetricsError).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
                metadataPasteButton(targetCount: selCount)
                if let task = batchMetricsTask {
                    TroveGlassIconButton(
                        systemImage: "xmark.circle",
                        accessibilityTitle: TroveL10n.t("organize.stop", fallback: "停止统计")
                    ) {
                        task.cancel()
                        batchMetricsTask = nil
                        cachedBatchMetrics = nil
                        batchMetricsError = TroveL10n.t("organize.cancelled", fallback: "已停止统计")
                    }
                } else {
                    TroveGlassIconButton(
                        systemImage: "arrow.clockwise",
                        accessibilityTitle: TroveL10n.t("organize.refresh", fallback: "刷新统计并重新排序")
                    ) {
                        refreshBatchMetricsCache(debounce: false, reorder: true)
                    }
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

            TroveGlassDivider()

            if appState.supportsCloudHydration, metrics != nil, batchMetricsTask == nil {
                VStack(alignment: .leading, spacing: 7) {
                    HStack(spacing: 6) {
                        Image(systemName: appState.isICloudLibrary ? "icloud" : appState.cloudStorageKind.sfSymbol)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(TroveL10n.t("inspector.s2.batch.icloud_residency", fallback: "iCloud 驻留状态"))
                            .font(.caption.weight(.semibold))
                    }
                    Text(TroveL10n.f("inspector.s2.batch.icloud_counts", fallback: "本地 %lld · 云端 %lld", downloadedIds.count, cloudOnlyIds.count))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    let actions = Group {
                        TroveGlassPillButton(
                            title: TroveL10n.f("inspector.s2.batch.icloud_download", fallback: "下载本地 (%lld)", cloudOnlyIds.count),
                            systemImage: "icloud.and.arrow.down",
                            style: .accent,
                            isDisabled: cloudOnlyIds.isEmpty,
                            fillWidth: true,
                            compact: true
                        ) {
                            Task { @MainActor in
                                _ = await appState.hydrateItems(ids: cloudOnlyIds)
                            }
                        }
                        if appState.supportsCloudEviction {
                            TroveGlassPillButton(
                                title: TroveL10n.f("inspector.s2.batch.icloud_evict", fallback: "释放空间 (%lld)", downloadedIds.count),
                                systemImage: "icloud.slash",
                                style: .subtle,
                                isDisabled: downloadedIds.isEmpty,
                                fillWidth: true,
                                compact: true
                            ) {
                                Task { @MainActor in
                                    _ = await appState.evictItems(ids: downloadedIds)
                                }
                            }
                        }
                    }
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 6) { actions }
                        VStack(spacing: 6) { actions }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 9)
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                .troveRecessedWell(cornerRadius: TroveGlassTokens.cardRadius)

                TroveGlassDivider()
            }

            if let metrics {
                VStack(spacing: 10) {
                    ratingAndTriageSection(star: metrics.uniformStar, triage: metrics.uniformTriage)
                    BatchDistributionView(appState: appState, summary: metrics)
                }
                .disabled(batchMetricsTask != nil)
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

                TroveGlassDivider()

                InspectorDisclosureSection(
                    TroveL10n.t("inspector.s2.batch.tags_folders_section", fallback: "批量标签与文件夹"),
                    count: metrics.order.count, animationsEnabled: animationsEnabled,
                    storageKey: "batch_tags_folders"
                ) {
                    BatchMembershipEditor(appState: appState, summary: metrics, draft: $inspector.newTagText)
                        .id(metrics.orderID)
                        .disabled(batchMetricsTask != nil)
                }
            }

            // Batch Annotation
            InspectorDisclosureSection(
                TroveL10n.t("inspector.s2.batch_note.section", fallback: "批量注释"),
                animationsEnabled: animationsEnabled,
                storageKey: "batch_annotation"
            ) {
                TroveGlassSegmentedControl(
                    options: BatchAnnotationMode.allCases,
                    selection: $batchAnnotationMode,
                    title: { $0.label },
                    compact: true,
                    darkStage: false,
                    equalWidth: false,
                    animationsEnabled: animationsEnabled
                )
                .fixedSize()
            } content: {
                VStack(alignment: .leading, spacing: 8) {
                    TroveGlassTextField(
                        placeholder: isAppendMode
                            ? TroveL10n.t("inspector.s2.batch_note.append_placeholder", fallback: "输入要追加到末尾的注释…")
                            : TroveL10n.t("inspector.s2.batch_note.overwrite_placeholder", fallback: "输入要批量覆盖所选素材的注释…"),
                        text: $batchAnnotationDraft,
                        axis: .vertical,
                        lineLimit: 2...4,
                        font: .caption,
                        isDisabled: !appState.isWritable,
                        paddingH: 8,
                        paddingV: 6,
                        accessibilityLabelText: TroveL10n.t("inspector.s2.batch_note.a11y", fallback: "批量注释输入")
                    )
                    .help(appState.isWritable
                        ? (isAppendMode
                            ? TroveL10n.t("inspector.s2.batch_note.append_tip", fallback: "将新注释安全追加到每项现有注释末尾")
                            : TroveL10n.t("inspector.s2.batch_note.overwrite_tip", fallback: "覆盖全部选中项的原有注释"))
                        : roReason)

                    HStack(spacing: 8) {
                        Button(TroveL10n.t("inspector.s2.batch_note.clear_btn", fallback: "清空注释…"), role: .destructive) {
                            confirmAndClearBatchAnnotations(count: selCount)
                        }
                        .buttonStyle(.plain)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.red.opacity(appState.isWritable ? 0.88 : 0.40))
                        .disabled(!appState.isWritable)

                        Spacer()

                        TroveGlassPillButton(
                            title: isAppendMode
                                ? TroveL10n.t("inspector.s2.batch_note.append_btn", fallback: "追加注释")
                                : TroveL10n.t("inspector.s2.batch_note.overwrite_btn", fallback: "覆盖注释"),
                            style: .accent,
                            isDisabled: !appState.isWritable || batchAnnotationDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                            compact: true
                        ) {
                            let text = batchAnnotationDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !text.isEmpty else { return }
                            if isAppendMode {
                                applyBatchAppendAnnotation(text)
                            } else {
                                Task { @MainActor in
                                    _ = await appState.batchUpdateAnnotation(text)
                                }
                            }
                        }
                    }
                }
            }

            TroveGlassDivider()

            // Batch Actions
            InspectorDisclosureSection(
                TroveL10n.t("inspector.s2.batch.actions_section", fallback: "批量操作"),
                animationsEnabled: animationsEnabled,
                storageKey: "batch_actions"
            ) {
                VStack(alignment: .leading, spacing: 8) {
                    LazyVGrid(
                        columns: [GridItem(.flexible(), spacing: 6), GridItem(.flexible(), spacing: 6)],
                        spacing: 6
                    ) {
                        TroveGlassPillButton(
                            title: TroveL10n.t("inspector.s2.batch.act.compare", fallback: "对比"),
                            systemImage: "rectangle.split.2x1",
                            style: .subtle,
                            isDisabled: appState.compareItemIndices != nil,
                            fillWidth: true,
                            compact: true
                        ) {
                            appState.openCompare()
                        }
                        .help("\(TroveL10n.termCompare) (C)")

                        TroveGlassPillButton(
                            title: TroveL10n.t("inspector.s2.batch.act.survey", fallback: "集中审视"),
                            systemImage: "square.grid.3x2",
                            style: .subtle,
                            fillWidth: true,
                            compact: true
                        ) {
                            appState.openSurvey()
                        }
                        .help("\(TroveL10n.termSurvey) (N)")

                        TroveGlassPillButton(
                            title: TroveL10n.t("inspector.s2.batch.act.stack", fallback: "成叠"),
                            systemImage: "square.stack.3d.up",
                            style: .subtle,
                            isDisabled: !appState.isWritable,
                            fillWidth: true,
                            compact: true
                        ) {
                            guard appState.isWritable else { return }
                            appState.createStackFromSelection()
                        }
                        .help(appState.isWritable ? TroveL10n.t("inspector.s2.batch.act.stack_tip", fallback: "合并为叠放组 (⌘G)") : roReason)

                        TroveGlassPillButton(
                            title: TroveL10n.termMoodboard,
                            systemImage: "rectangle.3.group",
                            style: .subtle,
                            isDisabled: !appState.isWritable,
                            fillWidth: true,
                            compact: true
                        ) {
                            guard appState.isWritable else { return }
                            _ = appState.addSelectedToMoodboard(boardId: appState.activeMoodboardId)
                        }
                        .help(appState.isWritable ? TroveL10n.t("inspector.s2.batch.act.moodboard_tip", fallback: "加入当前情绪板") : roReason)

                        TroveGlassPillButton(
                            title: TroveL10n.t("inspector.s2.batch.act.rename", fallback: "批量重命名…"),
                            systemImage: "pencil.and.list.clipboard",
                            style: .subtle,
                            isDisabled: !appState.isWritable,
                            fillWidth: true,
                            compact: true
                        ) {
                            appState.openBatchSheet(.batchRename)
                        }
                        .help(appState.isWritable ? TroveL10n.t("inspector.s2.batch.act.rename_tip", fallback: "前后缀、正则替换与序号模板批量重命名") : roReason)

                        TroveGlassPillButton(
                            title: TroveL10n.t("inspector.s2.batch.act.export", fallback: "导出…"),
                            systemImage: "square.and.arrow.up",
                            style: .subtle,
                            isDisabled: appState.isInPlaceOfflineReadOnly,
                            fillWidth: true,
                            compact: true
                        ) {
                            appState.openExportSheet()
                        }
                        .help(appState.isInPlaceOfflineReadOnly ? roReason : TroveL10n.t("inspector.s2.batch.act.export_tip", fallback: "导出或转码缩放所选素材 (⇧⌘E)"))

                        TroveGlassPillButton(
                            title: TroveL10n.t("inspector.s2.batch.act.shelf", fallback: "暂存"),
                            systemImage: "tray",
                            style: .subtle,
                            fillWidth: true,
                            compact: true
                        ) {
                            appState.toggleShelfForSelection()
                        }
                        .help(TroveL10n.t("inspector.s2.batch.act.shelf_tip", fallback: "加入暂存架 (B)"))

                        TroveGlassPillButton(
                            title: TroveL10n.termQuickLook,
                            systemImage: "eye",
                            style: .subtle,
                            fillWidth: true,
                            compact: true
                        ) {
                            appState.toggleQuickLook()
                        }
                        .help("\(TroveL10n.termQuickLook) (⌥Space / ⌘Y)")
                    }

                    TroveGlassDivider()

                    HStack(spacing: 12) {
                        if appState.scope == .trash {
                            TroveGlassPillButton(
                                title: appState.isInPlaceLibrary
                                    ? TroveL10n.t("inspector.s2.action.unhide", fallback: "取消隐藏")
                                    : TroveL10n.t("inspector.s2.batch.act.restore_all", fallback: "全部还原"),
                                systemImage: "arrow.uturn.backward",
                                style: .subtle,
                                isDisabled: !appState.isWritable,
                                compact: true
                            ) {
                                appState.restoreSelectedFromTrash()
                            }
                            .help(appState.isWritable ? appState.restoreFromTrashActionTitle : roReason)
                        } else {
                            TroveGlassPillButton(
                                title: appState.isInPlaceLibrary
                                    ? (
                                        appState.skipInPlaceHideConfirm
                                            ? TroveL10n.t("inspector.s2.batch.act.hide", fallback: "隐藏")
                                            : TroveL10n.t("inspector.s2.batch.act.hide_remove", fallback: "隐藏/移除")
                                    )
                                    : TroveL10n.t("inspector.s2.action.move_to_trash", fallback: "移到废纸篓"),
                                systemImage: appState.isInPlaceLibrary ? "eye.slash" : "trash",
                                style: .destructive,
                                isDisabled: !appState.isWritable,
                                compact: true
                            ) {
                                appState.moveSelectedToTrash()
                            }
                            .help(appState.isWritable ? "\(appState.moveToTrashActionTitle) (⌘⌫)" : roReason)
                        }
                        Spacer(minLength: 0)
                        TroveGlassPillButton(title: TroveL10n.t("inspector.s2.batch.act.deselect", fallback: "取消选择"), style: .subtle, compact: true) {
                            appState.clearSelection()
                        }
                    }

                }
            }
        }
    }

    private func confirmAndClearBatchAnnotations(count: Int) {
        pendingClearBatchAnnotationsCount = count
    }

    private func applyBatchAppendAnnotation(_ appendix: String) {
        guard let lib = appState.libHandle else { return }
        let ordered = appState.orderedSelectedIndices()
        guard !ordered.isEmpty else { return }
        Task { @MainActor in
            let prepared: (groups: [(text: String, ids: [String])], totalUpdated: Int) = await Task.detached(priority: .userInitiated) {
                // Group identical target annotation texts off-main so empty-note items batch into a single write without hitching the UI.
                var buckets: [String: [String]] = [:]
                var bucketOrder: [String] = []
                var totalUpdated = 0
                for idx in ordered {
                    guard let detail = lib.itemDetailDict(itemIdx: idx),
                          let iid = detail["id"] as? String, !iid.isEmpty else { continue }
                    let existing = ((detail["annotation"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    let merged = existing.isEmpty ? appendix : "\(existing)\n\(appendix)"
                    if buckets[merged] == nil { bucketOrder.append(merged) }
                    buckets[merged, default: []].append(iid)
                    totalUpdated += 1
                }
                let groups: [(text: String, ids: [String])] = bucketOrder.compactMap { txt in
                    guard let ids = buckets[txt], !ids.isEmpty else { return nil }
                    return (txt, ids)
                }
                return (groups, totalUpdated)
            }.value

            guard appState.libHandle === lib, prepared.totalUpdated > 0 else { return }
            let groups = prepared.groups
            let totalUpdated = prepared.totalUpdated
            let outcome = await appState.runSerializedWriteAsync(
                refreshQuery: true,
                operation: { handle, jdir in
                    var lastRes: [String: Any]? = nil
                    for g in groups {
                        let res = handle.updateItems(ids: g.ids, spec: ["annotation": g.text], journalDir: jdir)
                        lastRes = res
                        if (res?["status"] as? String) != "success" {
                            return res
                        }
                    }
                    return lastRes
                }
            )
            if outcome?.ok == true {
                batchAnnotationDraft = ""
                appState.showToast(TroveL10n.f("inspector.s2.batch_note.appended_toast", fallback: "已为 %lld 项素材追加注释", totalUpdated), undoable: true)
            } else {
                appState.showToast(outcome?.errorMessage ?? TroveL10n.t("inspector.s2.batch_note.append_failed_toast", fallback: "追加注释失败"), severity: .warning)
            }
        }
    }
}
