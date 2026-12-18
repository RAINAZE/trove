import AppKit
import SwiftUI

struct InspectorScopeOverview: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var searchDSL: SearchDSLStore
    @ObservedObject private var cloudSync: CloudSyncStore
    @ObservedObject private var faceEngine: FaceRecognitionEngine
    @ObservedObject private var aiModels: AIModelManager
    @ObservedObject private var extendedMeta: ExtendedMetadataStore
    @ObservedObject private var connectorStore = MoodboardConnectorStore.shared
    @ObservedObject private var atlasStore = AtlasCanvasStore.shared

    @ViewState private var isManageTagsHovered: Bool = false
    @ViewState private var isPersonFavHovered: Bool = false
    @ViewState private var renamingPerson: FacePersonRecord? = nil

    init(appState: AppState) {
        self.appState = appState
        self._searchDSL = ObservedObject(wrappedValue: appState.searchDSL)
        self._cloudSync = ObservedObject(wrappedValue: appState.cloudSync)
        self._faceEngine = ObservedObject(wrappedValue: appState.faceEngine)
        self._aiModels = ObservedObject(wrappedValue: appState.aiModels)
        self._extendedMeta = ObservedObject(wrappedValue: appState.extendedMeta)
    }

    private var animationsEnabled: Bool {
        appState.displayOptions.enableAnimations
    }

    private static func filterHex(forColorBucketKey key: String) -> String? {
        switch key.lowercased() {
        case "red": return "#FF3B30"
        case "orange": return "#FF9500"
        case "yellow": return "#FFCC00"
        case "green": return "#34C759"
        case "cyan", "aqua", "teal": return "#32ADE6"
        case "blue": return "#007AFF"
        case "purple": return "#AF52DE"
        case "pink", "magenta": return "#F45FB5"
        case "brown": return "#996B42"
        case "white", "gray", "grey", "black": return "grayscale"
        default: return nil
        }
    }

    var body: some View {
        let facets = appState.currentFacets

        Group {
            if case .person(let personName) = appState.scope {
                personDetailInspector(personName: personName, facets: facets)
            } else if appState.scope == .moodboards {
                moodboardScopeInspector
            } else {
                standardScopeInspector(facets: facets)
            }
        }
        .sheet(item: $renamingPerson) { person in
            PersonRenameSheet(appState: appState, faceEngine: faceEngine, person: person)
        }

    }

    private func standardScopeInspector(facets: QueryFacets) -> some View {
        let rawSymbol = appState.currentScopeSymbol
        let resolvedSymbol = (appState.layoutMode == .list && rawSymbol == "square.grid.2x2")
            ? "list.bullet"
            : rawSymbol

        return VStack(alignment: .leading, spacing: 15) {
            InspectorScopeHeaderView(
                symbol: resolvedSymbol,
                title: appState.currentScopeTitle,
                subtitle: appState.currentScopeSubtitle
            )
            .equatable()

            TroveGlassDivider()

            statusAndReadOnlySection

            ratingDistributionSection(starCounts: facets.starCounts)

            if !facets.formatCounts.isEmpty {
                TroveGlassDivider()
                formatDistributionSection(formatCounts: facets.formatCounts)
            }

            if !facets.colorCounts.isEmpty {
                TroveGlassDivider()
                colorDistributionSection(colorCounts: facets.colorCounts)
            }

            if !facets.topTags.isEmpty {
                TroveGlassDivider()
                topTagsSection(topTags: facets.topTags)
            }

            TroveGlassDivider()
            libraryInfoSection(initiallyExpanded: true)
        }
    }

    // MARK: - Moodboard Scope Inspector (`scope == .moodboards`)

    private var moodboardScopeInspector: some View {
        let boards = extendedMeta.doc.moodboards
        let activeBoard: MoodboardDoc? = {
            if let bid = appState.activeMoodboardId,
               let hit = boards.first(where: { $0.id == bid })
            {
                return hit
            }
            return boards.first
        }()
        let nodes = activeBoard?.items ?? []
        let assetCount = nodes.filter { $0.kind == .image || $0.kind == .pageExcerpt }.count
        let annotationCount = nodes.count - assetCount
        let lockedCount = nodes.filter(\.locked).count
        let libKey = appState.libraryPath.isEmpty ? "" : TrovePaths.libraryKey(for: URL(fileURLWithPath: appState.libraryPath))
        let connectorCount: Int = {
            guard let bid = activeBoard?.id else { return 0 }
            let sqliteEdges = atlasStore.edges(forBoardId: bid).count
            let legacyConns = !libKey.isEmpty ? connectorStore.connectors(forBoardId: bid, libKey: libKey).count : 0
            return max(sqliteEdges, legacyConns)
        }()

        let subtitle: String = {
            if boards.isEmpty {
                return TroveL10n.t("inspector.moodboard.empty_subtitle", fallback: "尚未创建情绪板")
            }
            return TroveL10n.f(
                "inspector.moodboard.subtitle_fmt",
                fallback: "共 %lld 个画板 · 当前 %lld 项元素",
                boards.count,
                nodes.count
            )
        }()

        return VStack(alignment: .leading, spacing: 15) {
            InspectorScopeHeaderView(
                symbol: "rectangle.3.group",
                title: activeBoard?.name ?? TroveL10n.termMoodboard,
                subtitle: subtitle
            )
            .equatable()

            TroveGlassDivider()

            statusAndReadOnlySection

            InspectorDisclosureSection(
                TroveL10n.t("inspector.moodboard.overview_title", fallback: "画板概览"),
                initiallyExpanded: true,
                animationsEnabled: animationsEnabled
            ) {
                VStack(alignment: .leading, spacing: 8) {
                    VStack(spacing: 4) {
                        inspectorMetricRow(
                            symbol: "photo.on.rectangle.angled",
                            label: TroveL10n.t("inspector.moodboard.asset_nodes", fallback: "素材节点"),
                            value: TroveFormat.count(assetCount)
                        )
                        inspectorMetricRow(
                            symbol: "note.text",
                            label: TroveL10n.t("inspector.moodboard.annotation_nodes", fallback: "便签 / 分区 / 色卡"),
                            value: TroveFormat.count(annotationCount)
                        )
                        inspectorMetricRow(
                            symbol: "point.topleft.down.to.point.bottomright.curvepath",
                            label: TroveL10n.t("inspector.moodboard.connectors", fallback: "关系连线"),
                            value: TroveFormat.count(connectorCount)
                        )
                        if lockedCount > 0 {
                            inspectorMetricRow(
                                symbol: "lock",
                                label: TroveL10n.t("inspector.moodboard.locked_nodes", fallback: "已锁定节点"),
                                value: TroveFormat.count(lockedCount)
                            )
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .troveRecessedWell(cornerRadius: TroveGlassTokens.controlRadius)

                    if nodes.isEmpty {
                        Text(
                            TroveL10n.t(
                                "inspector.moodboard.empty_hint",
                                fallback: "可从主画布拖入素材，或在画板内粘贴图片、右键添加便签、分区与色卡。"
                            )
                        )
                        .font(.caption)
                        .foregroundStyle(TroveGlassTokens.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            if boards.count > 1 {
                TroveGlassDivider()

                InspectorDisclosureSection(
                    TroveL10n.t("inspector.moodboard.boards_title", fallback: "切换画板"),
                    initiallyExpanded: true,
                    animationsEnabled: animationsEnabled
                ) {
                    VStack(spacing: 4) {
                        ForEach(boards) { board in
                            let isCurrent = board.id == activeBoard?.id
                            Button {
                                appState.activeMoodboardId = board.id
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: isCurrent ? "checkmark.circle.fill" : "rectangle.3.group")
                                        .font(.caption)
                                        .foregroundStyle(isCurrent ? Color.accentColor : TroveGlassTokens.secondaryText)
                                    Text(board.name)
                                        .font(.caption.weight(isCurrent ? .semibold : .regular))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Spacer(minLength: 4)
                                    Text(TroveFormat.count(board.items.count))
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(TroveGlassTokens.secondaryText)
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .background(
                                    isCurrent ? Color.accentColor.opacity(0.12) : Color.clear,
                                    in: RoundedRectangle(cornerRadius: TroveGlassTokens.controlRadius, style: .continuous)
                                )
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }

            TroveGlassDivider()

            InspectorDisclosureSection(
                TroveL10n.t("inspector.moodboard.actions_title", fallback: "快捷操作"),
                initiallyExpanded: true,
                animationsEnabled: animationsEnabled
            ) {
                VStack(alignment: .leading, spacing: 8) {
                    Button {
                        appState.toggleFloatingMoodboard(boardId: activeBoard?.id)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "pin")
                                .font(.caption.weight(.semibold))
                            Text(TroveL10n.t("inspector.moodboard.open_floating", fallback: "悬浮置顶参考板 (⌥⌘P)"))
                                .font(.caption.weight(.medium))
                            Spacer(minLength: 4)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .troveRecessedWell(cornerRadius: TroveGlassTokens.controlRadius)
                    }
                    .buttonStyle(.plain)

                    Text(
                        TroveL10n.t(
                            "inspector.moodboard.shortcuts_hint",
                            fallback: "画板撤销独立于素材库（⌘Z / ⇧⌘Z），支持 ⌘V 粘贴、⌘D 复制节点与方向键微调。"
                        )
                    )
                    .font(.caption2)
                    .foregroundStyle(TroveGlassTokens.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }

            TroveGlassDivider()
            libraryInfoSection(initiallyExpanded: false)
        }
    }

    // MARK: - Person Detail Inspector (`scope == .person(...)`)

    private func personDetailInspector(personName: String, facets: QueryFacets) -> some View {
        let person = appState.visiblePeopleCatalog.person(named: personName)
        let coverPath = person.flatMap { appState.peopleCover($0.id) }
        let displayTitle = person?.displayLabel ?? PeopleText.t("scope.unavailable")
        let isFavorite = person?.favorite ?? false
        let isHidden = person?.hidden ?? false

        return VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                PersonAvatarView(
                    path: coverPath,
                    size: 42,
                    reloadToken: person?.cover ?? 0
                )

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(displayTitle)
                            .font(.headline)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .truncationMode(.tail)

                        if isHidden {
                            Text(TroveL10n.t("people.scope.hidden_badge", fallback: "已隐藏"))
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(TroveGlassTokens.secondaryText)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(TroveGlassTokens.recessedWellFill, in: Capsule())
                        }
                    }

                    Text(appState.currentScopeSubtitle)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(TroveGlassTokens.secondaryText)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                if let person {
                    let favTitle = isFavorite
                        ? TroveL10n.t("people.action.unfavorite", fallback: "取消收藏")
                        : TroveL10n.t("people.action.favorite", fallback: "设为收藏人物")
                    Button {
                        faceEngine.toggleFavorite(pid: person.id, appState: appState)
                    } label: {
                        Label(favTitle, systemImage: isFavorite ? "heart.fill" : "heart")
                            .labelStyle(.iconOnly)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(isFavorite ? Color.pink : TroveGlassTokens.secondaryText)
                            .frame(width: 26, height: 26)
                            .background(
                                isPersonFavHovered ? TroveGlassTokens.rowHoverFill : Color.clear,
                                in: Circle()
                            )
                            .contentShape(Circle())
                    }
                    .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
                    .onHover { isPersonFavHovered = $0 }
                    .troveMotion(TroveMotion.hover, value: isPersonFavHovered, enabled: animationsEnabled)
                    .help(favTitle)
                    .accessibilityLabel(favTitle)
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

            if let person {
                VStack(spacing: 6) {
                    LazyVGrid(
                        columns: [GridItem(.flexible(), spacing: 6), GridItem(.flexible(), spacing: 6)],
                        spacing: 6
                    ) {
                        TroveGlassPillButton(
                            title: TroveL10n.t("people.action.rename_short", fallback: "重命名"),
                            systemImage: "pencil",
                            style: .subtle,
                            fillWidth: true,
                            compact: true
                        ) {
                            renamingPerson = person
                        }

                        TroveGlassPillButton(
                            title: TroveL10n.t("people.action.manage_faces", fallback: "管理人脸"),
                            systemImage: "person.crop.rectangle.stack",
                            style: .subtle,
                            fillWidth: true,
                            compact: true
                        ) {
                            appState.enterFaceGrid(person)
                        }

                        TroveGlassPillButton(
                            title: TroveL10n.t("inspector.people.merge_short", fallback: "合并…"),
                            systemImage: "arrow.triangle.merge",
                            style: .subtle,
                            isDisabled: appState.visiblePeopleCatalog.people.count <= 1,
                            fillWidth: true,
                            compact: true
                        ) {
                            appState.peopleWorkspace.mergeIDs = [person.id]
                        }

                        TroveGlassPillButton(
                            title: isHidden
                                ? TroveL10n.t("people.action.unhide", fallback: "恢复显示")
                                : TroveL10n.t("inspector.people.hide_short", fallback: "隐藏"),
                            systemImage: isHidden ? "eye" : "eye.slash",
                            style: .subtle,
                            fillWidth: true,
                            compact: true
                        ) {
                            faceEngine.toggleHidden(pid: person.id, appState: appState)
                        }
                    }

                    TroveGlassPillButton(
                        title: TroveL10n.f("people.action.write_tag_fmt", fallback: "将姓名写入素材标签 (#%@)", person.displayLabel),
                        systemImage: "tag",
                        style: .subtle,
                        isDisabled: !appState.isWritable,
                        fillWidth: true,
                        compact: true
                    ) {
                        guard appState.isWritable else {
                            appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
                            return
                        }
                        faceEngine.writePersonTagToLibrary(pid: person.id, appState: appState)
                    }
                    .help(appState.isWritable
                        ? TroveL10n.f("people.action.write_tag_fmt", fallback: "将姓名写入素材标签 (#%@)", person.displayLabel)
                        : appState.readOnlyReasonMessage)
                }
            }

            TroveGlassDivider()

            statusAndReadOnlySection

            ratingDistributionSection(starCounts: facets.starCounts)

            if !facets.formatCounts.isEmpty {
                TroveGlassDivider()
                formatDistributionSection(formatCounts: facets.formatCounts)
            }

            if !facets.colorCounts.isEmpty {
                TroveGlassDivider()
                colorDistributionSection(colorCounts: facets.colorCounts)
            }

            if !facets.topTags.isEmpty {
                TroveGlassDivider()
                topTagsSection(topTags: facets.topTags)
            }

            TroveGlassDivider()
            libraryInfoSection(initiallyExpanded: false)
        }
    }

    private func inspectorMetricRow(
        symbol: String,
        label: String,
        value: String,
        tint: Color = TroveGlassTokens.secondaryText
    ) -> some View {
        HStack(spacing: 6) {
            Image(systemName: symbol)
                .font(.system(size: 11))
                .foregroundStyle(tint)
                .frame(width: 14)
            Text(label)
                .font(.caption)
                .foregroundStyle(TroveGlassTokens.secondaryText)
                .lineLimit(1)
            Spacer(minLength: 4)
            Text(value)
                .font(.caption.monospacedDigit().weight(.medium))
                .foregroundStyle(.primary)
        }
    }

    @ViewBuilder
    private var statusAndReadOnlySection: some View {
        if appState.hasSyncConflict || !appState.cloudConflictVersions.isEmpty {
            let conflictCount = max(1, appState.syncConflictFiles.count + appState.cloudConflictVersions.count)
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                    Text(TroveL10n.t("inspector.scope.sync_conflict.title", fallback: "云同步冲突 · 只读保护"))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.red)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(TroveL10n.f("inspector.scope.sync_conflict.count", fallback: "%lld 处冲突", conflictCount))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.red.opacity(0.85))
                        .lineLimit(1)
                }
                Text(TroveL10n.t("inspector.scope.sync_conflict.desc", fallback: "检测到云盘冲突副本，已自动暂停写入以防止覆盖。请检视并合并后恢复编辑。"))
                    .font(.caption2)
                    .foregroundStyle(TroveGlassTokens.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                if !appState.syncConflictFiles.isEmpty {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(appState.syncConflictFiles.prefix(3)), id: \.self) { f in
                            Text("• \(URL(fileURLWithPath: f).lastPathComponent)")
                                .font(.system(size: 10.5).monospaced())
                                .foregroundStyle(TroveGlassTokens.secondaryText)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                }
                VStack(spacing: 6) {
                    TroveGlassPillButton(
                        title: TroveL10n.t("icloud.action.resolve_conflict", fallback: "检视并修复…"),
                        systemImage: "wrench.and.screwdriver",
                        style: .destructive,
                        fillWidth: true,
                        compact: true
                    ) {
                        appState.openBatchSheet(.syncConflict)
                    }
                    HStack(spacing: 6) {
                        TroveGlassPillButton(
                            title: TroveL10n.t("inspector.scope.sync_conflict.reveal_finder", fallback: "Finder 定位"),
                            style: .subtle,
                            fillWidth: true,
                            compact: true
                        ) {
                            appState.revealSyncConflictFilesInFinder()
                        }
                        TroveGlassPillButton(
                            title: TroveL10n.t("inspector.scope.sync_conflict.recheck", fallback: "重检"),
                            style: .subtle,
                            fillWidth: true,
                            compact: true
                        ) {
                            appState.refreshWritableStatus()
                        }
                    }
                }
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 10)
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            .troveRecessedWell(cornerRadius: TroveGlassTokens.cardRadius, tint: Color.red.opacity(0.08))
            .accessibilityElement(children: .contain)
            .accessibilityLabel(TroveL10n.f("inspector.scope.sync_conflict.a11y", fallback: "云同步冲突警告：检测到 %lld 个冲突副本", conflictCount))

            TroveGlassDivider()
        } else if appState.isInPlaceOfflineReadOnly {
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 6) {
                    Image(systemName: "externaldrive.badge.xmark").font(.caption).foregroundStyle(.orange)
                    Text(TroveL10n.t("inspector.scope.offline.title", fallback: "离线只读模式")).font(.caption.weight(.semibold)).foregroundStyle(.primary).lineLimit(1)
                    Spacer(minLength: 4)
                    TroveGlassPillButton(
                        title: appState.isReconcilingInPlace
                            ? TroveL10n.t("inspector.scope.offline.scanning", fallback: "扫描中…")
                            : TroveL10n.t("inspector.scope.offline.rescan", fallback: "重新扫描"),
                        style: .subtle,
                        isDisabled: appState.isReconcilingInPlace,
                        compact: true
                    ) {
                        Task {
                            _ = await appState.reconcileInPlaceLibrary(changedPaths: [], fullScan: true, silent: false)
                        }
                    }
                }
                Text(TroveL10n.t("inspector.scope.offline.desc", fallback: "原始磁盘卷未挂载或路径离线，已完整保留本地缓存索引供只读浏览，绝不清空记录。"))
                    .font(.caption2)
                    .foregroundStyle(TroveGlassTokens.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 10)
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            .troveRecessedWell(cornerRadius: TroveGlassTokens.cardRadius, tint: Color.orange.opacity(0.08))
            .accessibilityLabel(TroveL10n.t("inspector.scope.offline.a11y", fallback: "原位目录离线只读提示"))

            TroveGlassDivider()
        } else if !appState.isWritable {
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 6) {
                    Image(systemName: "lock.fill").font(.caption).foregroundStyle(.orange)
                    Text(appState.readOnlyBannerShortTitle).font(.caption.weight(.semibold)).foregroundStyle(.primary).lineLimit(1)
                    Spacer(minLength: 4)
                    TroveGlassPillButton(title: TroveL10n.t("inspector.scope.readonly.recheck", fallback: "重新检测"), style: .subtle, compact: true) {
                        appState.refreshWritableStatus()
                    }
                }
                Text(appState.readOnlyReasonMessage)
                    .font(.caption2)
                    .foregroundStyle(TroveGlassTokens.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 10)
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            .troveRecessedWell(cornerRadius: TroveGlassTokens.cardRadius, tint: Color.orange.opacity(0.08))
            .accessibilityLabel(TroveL10n.t("inspector.scope.readonly.a11y", fallback: "只读模式提示"))

            TroveGlassDivider()
        }
    }

    private func ratingDistributionSection(starCounts: [Int]) -> some View {
        InspectorDisclosureSection(
            TroveL10n.t("inspector.scope.rating", fallback: "评分"),
            animationsEnabled: animationsEnabled
        ) {
            let maxStarCount = max(1, starCounts.max() ?? 1)
            VStack(spacing: 2) {
                ForEach([5, 4, 3, 2, 1, 0] as [Int], id: \.self) { (star: Int) in
                    let cnt = star < starCounts.count ? starCounts[star] : 0
                    let isSelected = appState.filters.exactRating == star
                    InspectorProportionalBarRow(
                        count: cnt,
                        fraction: CGFloat(cnt) / CGFloat(maxStarCount),
                        isSelected: isSelected,
                        isDisabled: cnt == 0 && !isSelected,
                        animationsEnabled: animationsEnabled
                    ) {
                        appState.filters.minRating = nil
                        appState.filters.exactRating = isSelected ? nil : star
                        appState.showFilterBar = true
                        appState.runQueryAndLayout()
                    } leading: {
                        Text(star == 0 ? TroveL10n.t("inspector.scope.unrated", fallback: "未评分") : String(repeating: "★", count: star))
                            .font(.caption)
                            .foregroundStyle(star == 0 ? TroveGlassTokens.secondaryText : Color.orange.opacity(0.90))
                            .accessibilityLabel(star == 0
                                ? TroveL10n.t("inspector.scope.unrated", fallback: "未评分")
                                : TroveL10n.f("inspector.rating.star_n", fallback: "%d 星", star))
                            .lineLimit(1)
                            .frame(minWidth: 56, alignment: .leading)
                    }
                }
            }
        }
    }

    private func formatDistributionSection(formatCounts: [FormatStat]) -> some View {
        InspectorDisclosureSection(
            TroveL10n.t("inspector.scope.format", fallback: "格式"),
            animationsEnabled: animationsEnabled
        ) {
            let maxFmt = max(1, formatCounts.map(\.count).max() ?? 1)
            VStack(spacing: 2) {
                ForEach(formatCounts.prefix(6)) { fmt in
                    let isSel = appState.filters.formatKey == fmt.key
                    InspectorProportionalBarRow(
                        count: fmt.count,
                        fraction: CGFloat(fmt.count) / CGFloat(maxFmt),
                        isSelected: isSel,
                        animationsEnabled: animationsEnabled
                    ) {
                        appState.filters.formatKey = isSel ? nil : fmt.key
                        appState.showFilterBar = true
                        appState.runQueryAndLayout()
                    } leading: {
                        HStack(spacing: 6) {
                            Image(systemName: TroveFormat.sfSymbol(forFormatKey: fmt.key))
                                .font(.caption)
                                .foregroundStyle(isSel ? Color.accentColor : TroveGlassTokens.secondaryText)
                                .frame(width: 14)
                            Text(fmt.label)
                                .font(.caption)
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .frame(minWidth: 42, maxWidth: 76, alignment: .leading)
                                .help(fmt.label)
                        }
                    }
                }
            }
        }
    }

    private func colorDistributionSection(colorCounts: [FacetBucketStat]) -> some View {
        InspectorDisclosureSection(
            TroveL10n.t("inspector.scope.color", fallback: "色彩"),
            animationsEnabled: animationsEnabled
        ) {
            FlowLayout(spacing: 5, lineSpacing: 5) {
                ForEach(colorCounts.prefix(12)) { cb in
                    let targetHex = Self.filterHex(forColorBucketKey: cb.key)
                    let isSel = targetHex != nil && appState.filters.colorHex == targetHex
                    InspectorColorBucketChip(
                        color: TroveFormat.colorForBucketKey(cb.key),
                        label: cb.label,
                        count: cb.count,
                        isSelected: isSel,
                        isDisabled: targetHex == nil,
                        animationsEnabled: animationsEnabled
                    ) {
                        guard let targetHex else { return }
                        appState.showFilterBar = true
                        appState.filters.colorHex = isSel ? nil : targetHex
                        appState.runQueryAndLayout()
                    }
                    .equatable()
                }
            }
        }
    }

    private func topTagsSection(topTags: [SidebarTag]) -> some View {
        InspectorDisclosureSection(
            TroveL10n.t("inspector.scope.top_tags", fallback: "热门标签"),
            animationsEnabled: animationsEnabled
        ) {
            VStack(alignment: .leading, spacing: 8) {
                FlowLayout(spacing: 5, lineSpacing: 5) {
                    ForEach(topTags.prefix(16)) { tag in
                        InspectorTokenPill(
                            title: "#\(tag.name)",
                            count: tag.count,
                            onTap: { appState.setScope(.tag(tag.name)) }
                        )
                    }
                }

                Button {
                    appState.openBatchSheet(.tagManager)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "tag.fill").font(.system(size: 10, weight: .medium))
                        Text(TroveL10n.f("inspector.scope.manage_tags_fmt", fallback: "管理全部 %@ 个标签与分组…", TroveFormat.count(appState.tags.count)))
                            .font(.caption2.weight(.medium))
                            .lineLimit(1)
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
                    .background(
                        isManageTagsHovered ? TroveGlassTokens.rowHoverFill : Color.clear,
                        in: RoundedRectangle(cornerRadius: TroveGlassTokens.chipRadius, style: .continuous)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
                .onHover { isManageTagsHovered = $0 }
                .troveMotion(TroveMotion.hover, value: isManageTagsHovered, enabled: animationsEnabled)
            }
        }
    }

    private func libraryInfoSection(initiallyExpanded: Bool = true) -> some View {
        InspectorDisclosureSection(
            TroveL10n.t("inspector.scope.library", fallback: "资源库"),
            initiallyExpanded: initiallyExpanded,
            animationsEnabled: animationsEnabled
        ) {
            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 6) {
                    Text(TroveL10n.t("inspector.scope.library_mode", fallback: "库模式")).font(.caption).foregroundStyle(TroveGlassTokens.secondaryText)
                    Spacer(minLength: 4)
                    LibraryKindBadge(kind: appState.libraryKind, compact: false)
                }

                if appState.libraryKind == .eagleLegacy {
                    VStack(alignment: .leading, spacing: 7) {
                        Text(TroveL10n.t("inspector.scope.eagle_migrate_desc", fallback: "可一键无损升级为 Trove 原生库（.trovelib），同卷 APFS 零占盘且保留全部审片与 AI 索引。"))
                            .font(.caption2)
                            .foregroundStyle(TroveGlassTokens.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                        TroveGlassPillButton(
                            title: TroveL10n.t("inspector.scope.eagle_migrate_btn", fallback: "一键迁移为原生库…"),
                            systemImage: "arrow.triangle.2.circlepath",
                            style: .subtle,
                            fillWidth: true,
                            compact: true
                        ) {
                            appState.openSetupWizard(.migrate(preselectedSource: appState.libraryPath))
                        }
                    }
                    .padding(9)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .troveRecessedWell(cornerRadius: TroveGlassTokens.controlRadius, tint: Color.accentColor.opacity(0.07))
                } else if appState.libraryKind == .troveManaged {
                    Text(
                        appState.syncSafeMode
                            ? TroveL10n.t("inspector.scope.managed_sync_safe", fallback: "Trove 原生资源库 · 云同步安全模式")
                            : TroveL10n.t("inspector.scope.managed_wal", fallback: "Trove 原生资源库 · 高性能日志模式")
                    )
                    .font(.caption2)
                    .foregroundStyle(TroveGlassTokens.secondaryText)
                } else {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(TroveL10n.t("inspector.scope.inplace_desc", fallback: "原位文件夹模式（零拷贝 · 零私有文件污染 · 实时监听）"))
                            .font(.caption2)
                            .foregroundStyle(TroveGlassTokens.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                        if appState.isInPlaceOfflineReadOnly {
                            Label(TroveL10n.t("inspector.scope.inplace_offline", fallback: "磁盘目录当前离线（只读预览）"), systemImage: "externaldrive.badge.xmark")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.orange)
                        }
                    }
                }

                let compactPathDisplay: String = {
                    let raw = appState.libraryPath
                    if raw.contains("/var/folders/") || raw.hasPrefix("/tmp/") || raw.hasPrefix("/private/tmp/") {
                        let name = URL(fileURLWithPath: raw).lastPathComponent
                        return name.isEmpty ? raw : name
                    }
                    return (raw as NSString).abbreviatingWithTildeInPath
                }()

                VStack(alignment: .leading, spacing: 4) {
                    if appState.isInPlaceLibrary {
                        Text(TroveL10n.t("inspector.scope.disk_root", fallback: "磁盘根路径")).font(.caption2.weight(.medium)).foregroundStyle(TroveGlassTokens.secondaryText)
                    }
                    Text(compactPathDisplay)
                        .font(.caption2.monospaced())
                        .foregroundStyle(TroveGlassTokens.secondaryText)
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .troveRecessedWell(cornerRadius: TroveGlassTokens.controlRadius)
                        .help(appState.libraryPath)
                }

                if appState.isFileProviderCloudLibrary || appState.isICloudLibrary || appState.isCloudSyncedPath {
                    VStack(alignment: .leading, spacing: 7) {
                        HStack(spacing: 6) {
                            Image(systemName: appState.cloudSyncState.sfSymbol)
                                .font(.caption)
                                .foregroundStyle(appState.cloudSyncState.tintColor)
                            Text(appState.cloudSyncState.label).font(.caption2.weight(.semibold)).lineLimit(1)
                            Spacer(minLength: 4)
                            if appState.syncSafeMode {
                                AIStatusBadge(TroveL10n.t("inspector.scope.safe_mode_badge", fallback: "安全模式"), style: .active)
                            }
                        }
                        if appState.supportsCloudHydration {
                            ICloudStorageUsageBar(summary: appState.cloudStorageSummary)
                        }
                        HStack(spacing: 6) {
                            TroveGlassPillButton(title: TroveL10n.t("inspector.scope.manage_sync", fallback: "管理同步…"), systemImage: "icloud", style: .subtle, fillWidth: true, compact: true) {
                                appState.openSettings(tab: .sync)
                            }
                            if appState.libraryKind == .troveManaged {
                                TroveGlassPillButton(
                                    title: appState.isFileProviderCloudLibrary
                                        ? TroveL10n.t("inspector.scope.move_local", fallback: "移回本地…")
                                        : TroveL10n.t("inspector.scope.move_icloud", fallback: "移至 iCloud…"),
                                    systemImage: appState.isFileProviderCloudLibrary ? "internaldrive" : "icloud.and.arrow.up",
                                    style: .subtle,
                                    isDisabled: appState.hasSyncConflict || !appState.cloudConflictVersions.isEmpty,
                                    fillWidth: true,
                                    compact: true
                                ) {
                                    appState.openBatchSheet(.cloudMove)
                                }
                            }
                        }
                    }
                    .padding(9)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .troveRecessedWell(cornerRadius: TroveGlassTokens.controlRadius)
                }

                if appState.missingCount > 0 {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.orange)
                        Text(TroveL10n.f("inspector.scope.missing_files_fmt", fallback: "检测到 %@ 个缺失原文件", TroveFormat.count(appState.missingCount)))
                            .font(.caption2.weight(.medium))
                            .lineLimit(2)
                        Spacer(minLength: 4)
                        TroveGlassPillButton(title: TroveL10n.t("inspector.scope.repair", fallback: "修复…"), style: .destructive, compact: true) {
                            appState.openBatchSheet(.maintenance)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .troveRecessedWell(cornerRadius: TroveGlassTokens.controlRadius, tint: Color.orange.opacity(0.08))
                }

                LazyVGrid(columns: [GridItem(.flexible(), spacing: 6), GridItem(.flexible(), spacing: 6)], spacing: 6) {
                    TroveGlassPillButton(
                        title: TroveL10n.t("inspector.scope.reveal_finder", fallback: "Finder 显示"),
                        systemImage: "folder",
                        style: .subtle,
                        isDisabled: appState.isInPlaceOfflineReadOnly,
                        fillWidth: true,
                        compact: true
                    ) {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: appState.libraryPath)])
                    }

                    if appState.isInPlaceLibrary {
                        TroveGlassPillButton(
                            title: appState.isReconcilingInPlace
                                ? TroveL10n.t("inspector.scope.reconciling", fallback: "对账中…")
                                : TroveL10n.t("inspector.scope.reconcile", fallback: "扫描对账"),
                            systemImage: "arrow.triangle.2.circlepath",
                            style: .subtle,
                            isDisabled: appState.isReconcilingInPlace,
                            fillWidth: true,
                            compact: true
                        ) {
                            if appState.isInPlaceOfflineReadOnly {
                                Task {
                                    _ = await appState.reconcileInPlaceLibrary(changedPaths: [], fullScan: true, silent: false)
                                }
                            } else {
                                appState.triggerInPlaceRescan()
                            }
                        }
                    } else {
                        TroveGlassPillButton(title: TroveL10n.t("inspector.scope.reload_index", fallback: "刷新索引"), systemImage: "arrow.clockwise", style: .subtle, fillWidth: true, compact: true) {
                            appState.reloadLibrary()
                        }
                    }

                    TroveGlassPillButton(title: TroveL10n.t("inspector.scope.duplicates", fallback: "查重…"), systemImage: "doc.on.doc", style: .subtle, fillWidth: true, compact: true) {
                        appState.openBatchSheet(.duplicates)
                    }

                    TroveGlassPillButton(title: TroveL10n.t("inspector.scope.maintenance", fallback: "快照维护…"), systemImage: "wrench.and.screwdriver", style: .subtle, fillWidth: true, compact: true) {
                        appState.openBatchSheet(.maintenance)
                    }
                }
            }
        }
    }
}

struct InspectorScopeHeaderView: View, Equatable {
    let symbol: String
    let title: String
    let subtitle: String

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 20, weight: .regular))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(TroveGlassTokens.secondaryText)
                .frame(width: 24, height: 24)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                    .help(title)
                Text(subtitle)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(TroveGlassTokens.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Interactive Color Bucket Glass Chip

private struct InspectorColorBucketChip: View, Equatable {
    let color: Color
    let label: String
    let count: Int
    let isSelected: Bool
    let isDisabled: Bool
    var animationsEnabled: Bool = true
    let action: () -> Void

    @ViewState private var isHovered: Bool = false

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.label == rhs.label
            && lhs.count == rhs.count
            && lhs.isSelected == rhs.isSelected
            && lhs.isDisabled == rhs.isDisabled
            && lhs.animationsEnabled == rhs.animationsEnabled
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Circle()
                    .fill(color)
                    .frame(width: 10, height: 10)
                    .overlay(
                        Circle()
                            .strokeBorder(Color.primary.opacity(0.18), lineWidth: 0.5)
                    )
                Text(label)
                    .font(.caption)
                    .foregroundStyle(.primary)
                Text(TroveFormat.count(count))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(TroveGlassTokens.secondaryText)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3.5)
            .background(
                isSelected
                    ? TroveGlassTokens.rowSelectedFill
                    : (isHovered ? TroveGlassTokens.recessedWellHoverFill : TroveGlassTokens.recessedWellFill),
                in: Capsule()
            )
            .contentShape(Capsule())
        }
        .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
        .disabled(isDisabled)
        .opacity(isDisabled ? 0.45 : 1.0)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .onHover { isHovered = $0 }
        .troveMotion(TroveMotion.hover, value: isHovered, enabled: animationsEnabled)
        .troveMotion(TroveMotion.subtleState, value: isSelected, enabled: animationsEnabled)
    }
}

