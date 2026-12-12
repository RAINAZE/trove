import AppKit
import Foundation
import SwiftUI

final class PersonAvatarCache: @unchecked Sendable {
    static let shared = PersonAvatarCache()

    private let cache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.countLimit = 600
        return c
    }()
    private let lock = NSLock()
    private var mtimes: [String: Int64] = [:]

    /// Fast MainActor-safe memory lookup with zero filesystem syscalls.
    func cachedImage(forPath path: String) -> NSImage? {
        cache.object(forKey: path as NSString)
    }

    func clear() {
        cache.removeAllObjects()
        lock.lock()
        mtimes.removeAll()
        lock.unlock()
    }

    func invalidate(path: String) {
        cache.removeObject(forKey: path as NSString)
        lock.lock()
        mtimes.removeValue(forKey: path)
        lock.unlock()
    }

    /// Loads or refreshes an avatar off the main thread, validating file mtime off-main.
    func loadImage(atPath path: String) -> NSImage? {
        guard !ICloudPlatformService.isDataless(path: path) else { return nil }
        let attrs = try? FileManager.default.attributesOfItem(atPath: path)
        let modMs = Int64(((attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0) * 1000.0)

        lock.lock()
        let prevMod = mtimes[path]
        lock.unlock()

        if prevMod == modMs, let hit = cache.object(forKey: path as NSString) {
            return hit
        }

        let decoded = MediaImageDecoder.loadNSImage(atPath: path, maxPixelSize: 256)
        if let decoded {
            cache.setObject(decoded, forKey: path as NSString)
            lock.lock()
            mtimes[path] = modMs
            lock.unlock()
        }
        return decoded
    }
}

struct PersonAvatarView: View {
    let path: String?
    let size: CGFloat
    var cornerRadius: CGFloat? = nil
    var reloadToken: Int = 0
    @ViewState private var image: NSImage? = nil

    var body: some View {
        let displayImage: NSImage? = image ?? path.flatMap { p in
            p.isEmpty ? nil : PersonAvatarCache.shared.cachedImage(forPath: p)
        }

        let content = Group {
            if let img = displayImage {
                Image(nsImage: img)
                    .resizable()
                    .scaledToFill()
                    .frame(width: size, height: size, alignment: .center)
                    .clipped()
            } else {
                ZStack {
                    Color.primary.opacity(0.07)
                    Image(systemName: "person.fill")
                        .font(.system(size: max(10, size * 0.36)))
                        .foregroundStyle(.secondary.opacity(0.75))
                }
                .frame(width: size, height: size)
            }
        }
        .frame(width: size, height: size)
        .clipped()

        Group {
            if let cr = cornerRadius {
                content
                    .clipShape(RoundedRectangle(cornerRadius: cr, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: cr, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5)
                    )
            } else {
                content
                    .clipShape(Circle())
                    .overlay(
                        Circle()
                            .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.75)
                    )
            }
        }
        .task(id: "\(path ?? "")|\(reloadToken)") {
            guard let path, !path.isEmpty else {
                image = nil
                return
            }
            if let cached = PersonAvatarCache.shared.cachedImage(forPath: path) {
                image = cached
            }
            let decoded = await Task.detached(priority: .userInitiated) { () -> NSImage? in
                PersonAvatarCache.shared.loadImage(atPath: path)
            }.value
            if !Task.isCancelled {
                image = decoded
            }
        }
    }
}

// MARK: - Searchable Person Picker (Zero-Truncation Popover / Sheet Component)

struct SearchablePersonPickerView: View {
    @ObservedObject var faceEngine: FaceRecognitionEngine
    let title: String
    let excludingPersonIds: Set<String>
    let actionLabel: String
    let width: CGFloat?
    let isItemHidden: ((String) -> Bool)?
    let onSelect: (FacePersonRecord) -> Void
    let onCancel: (() -> Void)?

    @ViewState private var query: String = ""

    init(
        faceEngine: FaceRecognitionEngine,
        title: String,
        excludingPersonIds: Set<String> = [],
        actionLabel: String = TroveL10n.t("people.picker.select", fallback: "选择"),
        width: CGFloat? = 310,
        isItemHidden: ((String) -> Bool)? = nil,
        onSelect: @escaping (FacePersonRecord) -> Void,
        onCancel: (() -> Void)? = nil
    ) {
        self.faceEngine = faceEngine
        self.title = title
        self.excludingPersonIds = excludingPersonIds
        self.actionLabel = actionLabel
        self.width = width
        self.isItemHidden = isItemHidden
        self.onSelect = onSelect
        self.onCancel = onCancel
    }

    private var filteredTargets: [FacePersonRecord] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let source = isItemHidden.map { faceEngine.visiblePeople(excludingHiddenItem: $0) } ?? faceEngine.people
        let base = source.filter { !excludingPersonIds.contains($0.id) }
        guard !q.isEmpty else { return base }
        return base.filter { p in
            p.displayLabel.lowercased().contains(q)
                || p.name.lowercased().contains(q)
                || p.id.lowercased().contains(q)
        }
    }

    var body: some View {
        let targets = filteredTargets
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(title)
                    .font(.headline)
                    .lineLimit(1)
                Spacer()
                Text(TroveL10n.f("people.picker.count_fmt", fallback: "%d 位", targets.count))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField(
                    TroveL10n.t("people.picker.search_placeholder", fallback: "搜索人物姓名或编号…"),
                    text: $query
                )
                .textFieldStyle(.plain)
                .font(.subheadline)
                .accessibilityLabel(TroveL10n.t("people.picker.search_a11y", fallback: "搜索目标人物"))
                if !query.isEmpty {
                    let clearLabel = TroveL10n.t("people.picker.clear_search", fallback: "清除搜索词")
                    Button {
                        query = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help(clearLabel)
                    .accessibilityLabel(clearLabel)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(TroveGlassTokens.inputWellFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(TroveGlassTokens.specularBorder, lineWidth: 0.5)
            )

            if targets.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "person.crop.circle.badge.questionmark")
                        .font(.title3)
                        .foregroundStyle(.tertiary)
                    Text(TroveL10n.t("people.picker.empty", fallback: "没有匹配的人物"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: 120)
            } else {
                ScrollView {
                    LazyVStack(spacing: 4) {
                        ForEach(targets) { target in
                            SearchablePersonRow(
                                person: target,
                                coverPath: isItemHidden.map { faceEngine.safeCoverImagePath(for: target.id, excludingHiddenItem: $0) }
                                    ?? faceEngine.coverImagePath(for: target.id),
                                actionLabel: actionLabel
                            ) {
                                onSelect(target)
                            }
                        }
                    }
                    .padding(.vertical, 2)
                }
                .frame(minHeight: 160, maxHeight: 280)
            }

            if let onCancel {
                HStack {
                    Spacer()
                    Button(TroveL10n.t("common.cancel", fallback: "取消"), role: .cancel, action: onCancel)
                        .keyboardShortcut(.cancelAction)
                }
            }
        }
        .padding(16)
        .frame(width: width)
        .frame(maxWidth: width == nil ? .infinity : nil)
    }
}

private struct SearchablePersonRow: View {
    let person: FacePersonRecord
    let coverPath: String?
    let actionLabel: String
    let onTap: () -> Void

    @ViewState private var isHovered = false

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 10) {
                PersonAvatarView(path: coverPath, size: 30, reloadToken: person.cover)
                VStack(alignment: .leading, spacing: 2) {
                    Text(person.displayLabel)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(TroveL10n.f("people.scope.faces_count", fallback: "%d 张人脸", person.n))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 6)
                // Locked trailing slot prevents name truncation jitter on hover.
                Text(actionLabel)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Color.accentColor)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .opacity(isHovered ? 1 : 0)
                    .accessibilityHidden(!isHovered)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isHovered ? TroveGlassTokens.rowHoverFill : Color.clear)
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel(
            TroveL10n.f(
                "people.picker.row_a11y_fmt",
                fallback: "%@ %@，共 %d 张人脸",
                actionLabel,
                person.displayLabel,
                person.n
            )
        )
        .onHover { hovering in
            isHovered = hovering
        }
    }
}

// MARK: - Person Faces Detail Sheet

private struct SingleFaceMoveRequest: Identifiable {
    let id: Int
    var row: Int { id }
}

struct PersonFacesDetailSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var appState: AppState
    @ObservedObject var faceEngine: FaceRecognitionEngine
    let person: FacePersonRecord
    var onRequestRename: (FacePersonRecord) -> Void = { _ in }
    var onOpenItemInLightbox: ((String) -> Void)? = nil

    @ViewState private var selectedRows: Set<Int> = []
    @ViewState private var sortMode: PersonFacesSortMode = .quality
    @ViewState private var splitNameDraft: String = ""
    @ViewState private var showSplitPopover: Bool = false
    @ViewState private var showMovePopover: Bool = false
    @ViewState private var renamingPerson: FacePersonRecord? = nil
    @ViewState private var singleFaceMoveRequest: SingleFaceMoveRequest? = nil

    private var livePerson: FacePersonRecord {
        faceEngine.people.first(where: { $0.id == person.id }) ?? person
    }

    private var facesList: [FaceOverlayInfo] {
        faceEngine.faces(forPersonId: person.id, sortMode: sortMode) {
            appState.isItemHiddenInLockedVault(itemId: $0)
        }
    }

    var body: some View {
        let cur = livePerson
        let list = facesList
        let hasOtherPeople = faceEngine.people.contains { $0.id != cur.id }

        VStack(alignment: .leading, spacing: 0) {
            sheetHeader(person: cur, count: list.count)
                .padding(.horizontal, 20)
                .padding(.vertical, 16)

            Divider()

            VStack(alignment: .leading, spacing: 12) {
                sortAndHintStrip(list: list)

                if !selectedRows.isEmpty {
                    selectionToolbar(person: cur, hasOtherPeople: hasOtherPeople)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }

                if list.isEmpty {
                    TroveEmptyStateView {
                        Label(
                            TroveL10n.t("people.faces.empty_title", fallback: "暂无可显示的人脸"),
                            systemImage: "person.slash"
                        )
                    } description: {
                        Text(TroveL10n.t("people.faces.empty_desc", fallback: "此人物当前没有有效人脸记录。"))
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVGrid(
                            columns: [GridItem(.adaptive(minimum: 100, maximum: 118), spacing: 12)],
                            spacing: 12
                        ) {
                            ForEach(list) { face in
                                PersonFaceTile(
                                    face: face,
                                    isSelected: selectedRows.contains(face.row),
                                    isCover: cur.cover == face.row,
                                    showOutlierBadge: sortMode == .outlier,
                                    onTap: {
                                        if selectedRows.contains(face.row) {
                                            selectedRows.remove(face.row)
                                        } else {
                                            selectedRows.insert(face.row)
                                        }
                                    },
                                    onQuickPreview: {
                                        openInLightbox(itemId: face.itemId)
                                    }
                                )
                                .contextMenu {
                                    Button(TroveL10n.t("people.faces.view_in_lightbox", fallback: "在灯箱中查看原图")) {
                                        openInLightbox(itemId: face.itemId)
                                    }
                                    Divider()
                                    Button(TroveL10n.t("people.faces.set_cover", fallback: "设为封面")) {
                                        faceEngine.setCoverFace(pid: cur.id, faceRow: face.row, appState: appState)
                                    }
                                    Button(TroveL10n.t("people.faces.split_new", fallback: "拆分为新人物")) {
                                        faceEngine.splitFaces(fromPid: cur.id, faceRows: [face.row], appState: appState)
                                    }
                                    if hasOtherPeople {
                                        Button(TroveL10n.t("people.faces.move_to_other", fallback: "移至其他人物…")) {
                                            singleFaceMoveRequest = SingleFaceMoveRequest(id: face.row)
                                        }
                                    }
                                    Divider()
                                    Button(
                                        TroveL10n.t("people.faces.ignore_false_positive", fallback: "忽略误检"),
                                        role: .destructive
                                    ) {
                                        faceEngine.ignoreFaces(faceRows: [face.row], appState: appState)
                                    }
                                }
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    .troveSoftTopScrollEdge()
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 12)
            .padding(.bottom, 16)
        }
        .animation(.easeOut(duration: 0.16), value: selectedRows.isEmpty)
        .onAppear {
            if !faceEngine.people.contains(where: { $0.id == person.id }) || facesList.isEmpty {
                closeChildModalsAndDismiss()
            }
        }
        .troveOnChange(of: list.map(\.row)) { _, validRows in
            if !selectedRows.isEmpty {
                selectedRows.formIntersection(Set(validRows))
            }
            if validRows.isEmpty || !faceEngine.people.contains(where: { $0.id == person.id }) {
                closeChildModalsAndDismiss()
            }
        }
        .troveOnChange(of: faceEngine.people.map(\.id)) { _, validPersonIds in
            if !validPersonIds.contains(person.id) {
                closeChildModalsAndDismiss()
            }
        }
        .sheet(item: $renamingPerson) { target in
            PersonRenameSheet(appState: appState, faceEngine: faceEngine, person: target)
        }
        .sheet(item: $singleFaceMoveRequest) { req in
            SearchablePersonPickerView(
                faceEngine: faceEngine,
                title: TroveL10n.t("people.faces.move_single_title", fallback: "将此人脸移至…"),
                excludingPersonIds: [cur.id],
                actionLabel: TroveL10n.t("people.faces.move_action", fallback: "移入"),
                width: nil,
                isItemHidden: { appState.isItemHiddenInLockedVault(itemId: $0) },
                onSelect: { target in
                    faceEngine.moveFaces(
                        fromPid: cur.id,
                        faceRows: [req.row],
                        toPid: target.id,
                        appState: appState
                    )
                    selectedRows.remove(req.row)
                    singleFaceMoveRequest = nil
                },
                onCancel: {
                    singleFaceMoveRequest = nil
                }
            )
            .frame(minWidth: 340, idealWidth: 360)
        }
        .frame(minWidth: 640, idealWidth: 760, minHeight: 480, idealHeight: 580)
    }

    private func closeChildModalsAndDismiss() {
        showSplitPopover = false
        showMovePopover = false
        renamingPerson = nil
        singleFaceMoveRequest = nil
        dismiss()
    }

    private func openInLightbox(itemId: String) {
        if let onOpenItemInLightbox {
            dismiss()
            onOpenItemInLightbox(itemId)
            return
        }
        dismiss()
        appState.openItemInLightboxFromPeople(itemId: itemId, highlightPersonId: person.id)
    }

    // MARK: - Sheet Header

    private func sheetHeader(person cur: FacePersonRecord, count: Int) -> some View {
        HStack(spacing: 12) {
            PersonAvatarView(
                path: faceEngine.safeCoverImagePath(for: cur.id) { appState.isItemHiddenInLockedVault(itemId: $0) },
                size: 48,
                reloadToken: cur.cover
            )
            .shadow(color: TroveGlassTokens.panelShadow, radius: 4, y: 1)

            VStack(alignment: .leading, spacing: 2) {
                Text(cur.displayLabel)
                    .font(.title3.weight(.semibold))
                    .lineLimit(1)
                Text(TroveL10n.f("people.scope.faces_count", fallback: "%d 张人脸", count))
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 12)

            HStack(spacing: 8) {
                Button(TroveL10n.t("people.action.rename_ellipsis", fallback: "重命名…")) {
                    // Present directly as a child sheet to prevent dismiss+present sheet race
                    // and keep the user inside Manage Faces after renaming.
                    renamingPerson = cur
                }
                .buttonStyle(.bordered)
                .accessibilityLabel(TroveL10n.f("people.faces.rename_a11y_fmt", fallback: "重命名人物 %@", cur.displayLabel))

                if appState.scope != .person(cur.displayLabel) {
                    Button(TroveL10n.t("people.faces.view_in_wall", fallback: "在图墙查看")) {
                        dismiss()
                        appState.setScope(.person(cur.displayLabel))
                    }
                    .buttonStyle(.borderedProminent)
                    .accessibilityLabel(TroveL10n.t("people.faces.view_in_wall_a11y", fallback: "在图墙中查看此人物的全部素材"))
                }

                Divider()
                    .frame(height: 18)
                    .padding(.horizontal, 2)

                Button(TroveL10n.t("common.done", fallback: "完成"), role: .cancel) {
                    dismiss()
                }
                .buttonStyle(.bordered)
                .keyboardShortcut(.cancelAction)
            }
        }
    }

    private func sortAndHintStrip(list: [FaceOverlayInfo]) -> some View {
        let allSelected = !list.isEmpty && selectedRows.count == list.count

        return HStack(spacing: 10) {
            Picker(TroveL10n.t("people.faces.sort_label", fallback: "排序方式"), selection: $sortMode) {
                ForEach(PersonFacesSortMode.allCases) { mode in
                    Text(mode.label).tag(mode)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .controlSize(.small)
            .frame(maxWidth: 300)
            .accessibilityLabel(TroveL10n.t("people.faces.sort_a11y", fallback: "人脸列表排序方式"))

            if !list.isEmpty {
                Button(
                    allSelected
                        ? TroveL10n.t("people.faces.deselect_all", fallback: "取消全选")
                        : TroveL10n.t("people.faces.select_all", fallback: "全选")
                ) {
                    if allSelected {
                        selectedRows.removeAll()
                    } else {
                        selectedRows = Set(list.map(\.row))
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .keyboardShortcut("a", modifiers: .command)
            }

            Spacer(minLength: 8)

            if sortMode == .outlier {
                Text(TroveL10n.t("people.faces.hint_outlier", fallback: "与质心差异最大的人脸排在最前，便于快速剔除误聚"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            } else {
                Text(TroveL10n.t("people.faces.hint_default", fallback: "点按多选，双击或点按预览图标查看原图"))
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
    }

    // MARK: - Selection Toolbar

    private func selectionToolbar(person cur: FacePersonRecord, hasOtherPeople: Bool) -> some View {
        HStack(spacing: 8) {
            Text(TroveL10n.f("people.faces.selected_count_fmt", fallback: "已选 %d 张", selectedRows.count))
                .font(.subheadline.weight(.medium).monospacedDigit())
                .foregroundStyle(.primary)

            Spacer(minLength: 8)

            if selectedRows.count == 1, let row = selectedRows.first {
                Button(TroveL10n.t("people.faces.set_cover", fallback: "设为封面")) {
                    faceEngine.setCoverFace(pid: cur.id, faceRow: row, appState: appState)
                    selectedRows.removeAll()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            Button(TroveL10n.t("people.faces.split_new_ellipsis", fallback: "拆分为新人物…")) {
                splitNameDraft = ""
                showSplitPopover = true
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .popover(isPresented: $showSplitPopover, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 12) {
                    Text(TroveL10n.t("people.faces.split_new", fallback: "拆分为新人物"))
                        .font(.headline)
                    TextField(
                        TroveL10n.t("people.faces.split_placeholder", fallback: "输入姓名（可留空）"),
                        text: $splitNameDraft
                    )
                    .textFieldStyle(.roundedBorder)
                    .onSubmit {
                        commitSplit(fromPid: cur.id)
                    }
                    HStack {
                        Spacer()
                        Button(TroveL10n.t("common.cancel", fallback: "取消"), role: .cancel) {
                            showSplitPopover = false
                        }
                        .keyboardShortcut(.cancelAction)
                        Button(TroveL10n.t("people.faces.split_confirm", fallback: "拆分")) {
                            commitSplit(fromPid: cur.id)
                        }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                    }
                }
                .padding(16)
                .frame(width: 268)
            }

            if hasOtherPeople {
                Button(TroveL10n.t("people.faces.move_ellipsis", fallback: "移至…")) {
                    showMovePopover = true
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .accessibilityLabel(TroveL10n.t("people.faces.move_a11y", fallback: "将选中人脸移至其他人物"))
                .popover(isPresented: $showMovePopover, arrowEdge: .bottom) {
                    SearchablePersonPickerView(
                        faceEngine: faceEngine,
                        title: TroveL10n.f("people.faces.move_title_fmt", fallback: "将 %d 张人脸移至…", selectedRows.count),
                        excludingPersonIds: [cur.id],
                        actionLabel: TroveL10n.t("people.faces.move_action", fallback: "移入"),
                        isItemHidden: { appState.isItemHiddenInLockedVault(itemId: $0) },
                        onSelect: { target in
                            faceEngine.moveFaces(
                                fromPid: cur.id,
                                faceRows: Array(selectedRows),
                                toPid: target.id,
                                appState: appState
                            )
                            selectedRows.removeAll()
                            showMovePopover = false
                        }
                    )
                }
            }

            Button(TroveL10n.t("people.faces.ignore_false_positive", fallback: "忽略误检"), role: .destructive) {
                faceEngine.ignoreFaces(faceRows: Array(selectedRows), appState: appState)
                selectedRows.removeAll()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            Button(TroveL10n.t("people.faces.clear_selection", fallback: "取消选择")) {
                selectedRows.removeAll()
            }
            .buttonStyle(.borderless)
            .controlSize(.small)
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(
            TroveGlassTokens.recessedWellFill,
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(TroveGlassTokens.specularBorder, lineWidth: 0.5)
        )
    }

    private func commitSplit(fromPid: String) {
        faceEngine.splitFaces(
            fromPid: fromPid,
            faceRows: Array(selectedRows),
            newName: splitNameDraft,
            appState: appState
        )
        selectedRows.removeAll()
        showSplitPopover = false
    }
}

// MARK: - Clean Apple Photos-Style Face Tile

private struct PersonFaceTile: View {
    let face: FaceOverlayInfo
    let isSelected: Bool
    let isCover: Bool
    let showOutlierBadge: Bool
    let onTap: () -> Void
    let onQuickPreview: () -> Void

    @ViewState private var isHovered: Bool = false

    private let tileSize: CGFloat = 100

    private var tooltipText: String {
        let qualityPct = Int((face.quality * 100).rounded())
        var parts = [TroveL10n.f("people.faces.tooltip_quality_fmt", fallback: "清晰度 %d%%", qualityPct)]
        if let sim = face.centroidSimilarity {
            parts.append(TroveL10n.f("people.faces.tooltip_similarity_fmt", fallback: "质心相似 %d%%", Int((sim * 100).rounded())))
        }
        if isCover { parts.append(TroveL10n.t("people.faces.tooltip_cover", fallback: "当前封面")) }
        if face.pinned { parts.append(TroveL10n.t("people.faces.tooltip_pinned", fallback: "已锁定")) }
        parts.append(TroveL10n.t("people.faces.tooltip_actions", fallback: "点按选择 · 双击查看原图"))
        return parts.joined(separator: " · ")
    }

    var body: some View {
        let previewHelp = TroveL10n.t("people.faces.quick_preview_help", fallback: "在灯箱中查看原图")

        ZStack {
            Button(action: onTap) {
                ZStack {
                    PersonAvatarView(path: face.cropPath, size: tileSize, cornerRadius: 12)

                    // Top-left: pinned + outlier similarity badges
                    if face.pinned || (showOutlierBadge && face.centroidSimilarity != nil) {
                        VStack {
                            HStack(spacing: 4) {
                                if face.pinned {
                                    Image(systemName: "pin.fill")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.primary)
                                        .frame(width: 18, height: 18)
                                        .background(.ultraThinMaterial, in: Circle())
                                        .environment(\.colorScheme, .dark)
                                }
                                if showOutlierBadge, let sim = face.centroidSimilarity {
                                    let pct = Int((sim * 100).rounded())
                                    let isLikelyOutlier = sim < 0.56
                                    Text("\(pct)%")
                                        .font(.caption2.weight(.semibold).monospacedDigit())
                                        .foregroundStyle(.primary)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background {
                                            if isLikelyOutlier {
                                                Capsule().fill(Color.orange.opacity(0.90))
                                            } else {
                                                Capsule().fill(.ultraThinMaterial)
                                            }
                                        }
                                        .environment(\.colorScheme, .dark)
                                }
                                Spacer()
                            }
                            Spacer()
                        }
                        .padding(6)
                    }

                    // Top-right: clear localized Cover capsule badge (distinct from Rating/Favorite stars)
                    if isCover {
                        VStack {
                            HStack {
                                Spacer()
                                Text(TroveL10n.t("people.faces.cover_badge", fallback: "封面"))
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.primary)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color.accentColor, in: Capsule())
                                    .environment(\.colorScheme, .dark)
                            }
                            Spacer()
                        }
                        .padding(6)
                    }

                    // Bottom-right: selection checkmark indicator
                    if isSelected || isHovered {
                        VStack {
                            Spacer()
                            HStack {
                                Spacer()
                                if isSelected {
                                    Image(systemName: "checkmark.circle.fill")
                                        .font(.title3.weight(.semibold))
                                        .symbolRenderingMode(.palette)
                                        .foregroundStyle(.primary, Color.accentColor)
                                        .environment(\.colorScheme, .dark)
                                        .shadow(color: TroveGlassTokens.panelShadow, radius: 2, y: 1)
                                } else {
                                    Image(systemName: "circle")
                                        .font(.title3.weight(.medium))
                                        .foregroundStyle(.primary.opacity(0.92))
                                        .background(.ultraThinMaterial, in: Circle())
                                        .environment(\.colorScheme, .dark)
                                        .shadow(color: TroveGlassTokens.panelShadow, radius: 2, y: 1)
                                }
                            }
                        }
                        .padding(6)
                    }
                }
                .frame(width: tileSize, height: tileSize)
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(
                            isSelected
                                ? Color.accentColor
                                : (isHovered ? Color.primary.opacity(0.22) : Color.clear),
                            lineWidth: isSelected ? 2.5 : 1
                        )
                )
                .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            .buttonStyle(.plain)
            .help(tooltipText)
            .accessibilityLabel(tooltipText)
            .simultaneousGesture(
                TapGesture(count: 2).onEnded {
                    onQuickPreview()
                }
            )
        }
        .overlay(alignment: .bottomLeading) {
            // Dedicated non-mutating hover preview button (outside selection Button so it never toggles selection)
            Button(action: onQuickPreview) {
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 22, height: 22)
                    .background(.ultraThinMaterial, in: Circle())
                    .environment(\.colorScheme, .dark)
                    .shadow(color: TroveGlassTokens.panelShadow, radius: 2, y: 1)
            }
            .buttonStyle(.plain)
            .padding(6)
            .opacity(isHovered ? 1 : 0)
            .allowsHitTesting(isHovered)
            .accessibilityHidden(!isHovered)
            .help(previewHelp)
            .accessibilityLabel(previewHelp)
        }
        .shadow(
            color: TroveGlassTokens.panelShadow.opacity(isHovered ? 1.0 : 0.6),
            radius: isHovered ? 6 : 3,
            y: isHovered ? 2 : 1
        )
        .scaleEffect(isHovered ? 1.02 : 1.0)
        .animation(.easeOut(duration: 0.14), value: isHovered)
        .onHover { hovering in
            isHovered = hovering
        }
    }
}

// MARK: - Shared Person Rename & Merge Sheets

private struct RenameCollisionState: Equatable {
    let existingPid: String
    let existingName: String
    let existingFaceCount: Int
}

struct PersonRenameSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var appState: AppState
    @ObservedObject var faceEngine: FaceRecognitionEngine
    let person: FacePersonRecord
    @ViewState private var nameDraft: String = ""
    @ViewState private var collision: RenameCollisionState? = nil

    private var trimmedDraft: String {
        nameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var originalTrimmedName: String {
        person.name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isUnchanged: Bool {
        trimmedDraft == originalTrimmedName
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(TroveL10n.f("people.rename.title_fmt", fallback: "重命名「%@」", person.displayLabel))
                .font(.headline)
            Text(TroveL10n.t("people.rename.desc", fallback: "命名后将锁定此人物的人脸分配；若与已有姓名重复，可确认是否合并。"))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            TextField(TroveL10n.t("people.rename.placeholder", fallback: "输入人物姓名"), text: $nameDraft)
                .textFieldStyle(.roundedBorder)
                .onSubmit {
                    commitRename()
                }

            if let col = collision {
                collisionBanner(col)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }

            HStack(spacing: 8) {
                if person.isNamed {
                    Button(TroveL10n.t("people.rename.clear_name", fallback: "清除姓名")) {
                        faceEngine.clearPersonName(pid: person.id, appState: appState)
                        dismiss()
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                }

                Spacer()

                Button(TroveL10n.t("common.cancel", fallback: "取消"), role: .cancel) {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button(TroveL10n.t("people.action.rename_short", fallback: "重命名")) {
                    commitRename()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(trimmedDraft.isEmpty || isUnchanged)
            }
        }
        .padding(20)
        .frame(minWidth: 380, idealWidth: 400)
        .animation(.easeOut(duration: 0.16), value: collision != nil)
        .onAppear {
            nameDraft = person.name
            collision = nil
        }
        .troveOnChange(of: person.id) { _, _ in
            nameDraft = person.name
            collision = nil
        }
        .troveOnChange(of: nameDraft) { _, _ in
            if collision != nil {
                collision = nil
            }
        }
    }

    @ViewBuilder
    private func collisionBanner(_ col: RenameCollisionState) -> some View {
        let existingRecord = faceEngine.people.first(where: { $0.id == col.existingPid })
        let coverPath = faceEngine.safeCoverImagePath(for: col.existingPid) {
            appState.isItemHiddenInLockedVault(itemId: $0)
        }

        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                PersonAvatarView(
                    path: coverPath,
                    size: 32,
                    reloadToken: existingRecord?.cover ?? 0
                )
                VStack(alignment: .leading, spacing: 2) {
                    Text(TroveL10n.f("people.rename.collision_title_fmt", fallback: "已存在同名人物「%@」", col.existingName))
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(TroveL10n.f("people.scope.faces_count", fallback: "%d 张人脸", col.existingFaceCount))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
            }

            Text(TroveL10n.t("people.rename.collision_desc", fallback: "可将当前人物的全部人脸合并到该人物，或改用其他姓名。"))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                Spacer()
                Button(TroveL10n.f("people.rename.merge_into_fmt", fallback: "合并到「%@」", col.existingName)) {
                    let outcome = faceEngine.renamePerson(
                        pid: person.id,
                        newName: col.existingName,
                        appState: appState,
                        allowMergeOnCollision: true,
                        showCollisionToast: false
                    )
                    if case .mergedInto = outcome {
                        dismiss()
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
        }
        .padding(12)
        .background(
            Color.orange.opacity(0.10),
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.32), lineWidth: 0.75)
        )
    }

    private func commitRename() {
        let next = trimmedDraft
        guard !next.isEmpty, !isUnchanged else { return }
        let outcome = faceEngine.renamePerson(
            pid: person.id,
            newName: next,
            appState: appState,
            allowMergeOnCollision: false,
            showCollisionToast: false
        )
        switch outcome {
        case .nameCollision(let existingPid, let existingName, let existingFaceCount):
            collision = RenameCollisionState(
                existingPid: existingPid,
                existingName: existingName,
                existingFaceCount: existingFaceCount
            )
        case .renamed, .mergedInto, .cleared, .unchanged:
            dismiss()
        }
    }
}

struct PersonMergeSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var appState: AppState
    @ObservedObject var faceEngine: FaceRecognitionEngine
    let source: FacePersonRecord

    var body: some View {
        SearchablePersonPickerView(
            faceEngine: faceEngine,
            title: TroveL10n.f("people.merge.title_fmt", fallback: "将「%@」(%d 张) 合并到…", source.displayLabel, source.n),
            excludingPersonIds: [source.id],
            actionLabel: TroveL10n.t("people.merge.action", fallback: "合并到此人"),
            width: nil,
            isItemHidden: { appState.isItemHiddenInLockedVault(itemId: $0) },
            onSelect: { target in
                faceEngine.mergePeople(sourcePids: [source.id], targetPid: target.id, appState: appState)
                dismiss()
            },
            onCancel: {
                dismiss()
            }
        )
        .frame(minWidth: 340, idealWidth: 360)
    }
}

// MARK: - Active Person Scope Context Strip (Top Floating Glass Bar in `.person(...)` View)

struct PersonScopeContextStrip: View {
    @ObservedObject var appState: AppState
    @ObservedObject var faceEngine: FaceRecognitionEngine
    let personName: String
    let availableWidth: CGFloat

    @ViewState private var isFavHovered: Bool = false
    @ViewState private var renamingPerson: FacePersonRecord? = nil
    @ViewState private var mergingSource: FacePersonRecord? = nil
    @ViewState private var detailPerson: FacePersonRecord? = nil

    private var livePerson: FacePersonRecord? {
        faceEngine.person(matchingDisplayLabel: personName)
    }

    var body: some View {
        let person = livePerson
        let coverPath = person.flatMap {
            faceEngine.safeCoverImagePath(for: $0.id) { appState.isItemHiddenInLockedVault(itemId: $0) }
        }
        let displayTitle = person?.displayLabel ?? personName
        let isFavorite = person?.favorite ?? false
        let isHidden = person?.hidden ?? false
        let animOn = appState.displayOptions.enableAnimations

        HStack(spacing: 8) {
            PersonAvatarView(
                path: coverPath,
                size: 24,
                reloadToken: person?.cover ?? 0
            )

            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(displayTitle)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)

                if isHidden {
                    Text(TroveL10n.t("people.scope.hidden_badge", fallback: "已隐藏"))
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(TroveGlassTokens.recessedWellFill, in: Capsule())
                }
            }
            .layoutPriority(-1)

            Spacer(minLength: 8)

            if let person {
                let favActionTitle = isFavorite
                    ? TroveL10n.t("people.action.unfavorite", fallback: "取消收藏")
                    : TroveL10n.t("people.action.favorite", fallback: "设为收藏人物")
                HStack(spacing: 6) {
                    Button {
                        faceEngine.toggleFavorite(pid: person.id, appState: appState)
                    } label: {
                        Label(favActionTitle, systemImage: isFavorite ? "heart.fill" : "heart")
                            .labelStyle(.iconOnly)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(isFavorite ? Color.pink : Color.secondary)
                            .frame(width: 26, height: 26)
                            .background(
                                isFavHovered ? TroveGlassTokens.rowHoverFill : Color.clear,
                                in: Circle()
                            )
                            .contentShape(Circle())
                    }
                    .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
                    .onHover { isFavHovered = $0 }
                    .troveMotion(TroveMotion.hover, value: isFavHovered, enabled: animOn)
                    .help(favActionTitle)
                    .accessibilityLabel(favActionTitle)

                    if availableWidth >= 460 {
                        TroveGlassPillButton(
                            title: TroveL10n.t("people.action.rename_short", fallback: "重命名"),
                            systemImage: "pencil",
                            style: .subtle,
                            compact: true
                        ) {
                            renamingPerson = person
                        }
                        .help(TroveL10n.t("people.action.rename_help", fallback: "重命名此人物"))
                    }

                    if availableWidth >= 340 {
                        TroveGlassPillButton(
                            title: TroveL10n.t("people.action.manage_faces", fallback: "管理人脸"),
                            systemImage: "person.crop.rectangle.stack",
                            style: .subtle,
                            compact: true
                        ) {
                            detailPerson = person
                        }
                        .help(TroveL10n.t("people.action.manage_faces_help", fallback: "查看、拆分、更换封面或忽略误检人脸"))
                    }

                    Menu {
                        Button(TroveL10n.t("people.action.rename_ellipsis", fallback: "重命名…")) {
                            renamingPerson = person
                        }
                        Button(TroveL10n.f("people.action.manage_faces_count", fallback: "管理全部人脸 (%d 张)…", person.n)) {
                            detailPerson = person
                        }
                        if faceEngine.people.count > 1 {
                            Button(TroveL10n.t("people.action.merge_ellipsis", fallback: "合并到其他人物…")) {
                                mergingSource = person
                            }
                        }
                        Button(isFavorite
                            ? TroveL10n.t("people.action.unfavorite", fallback: "取消收藏")
                            : TroveL10n.t("people.action.favorite", fallback: "设为收藏人物"))
                        {
                            faceEngine.toggleFavorite(pid: person.id, appState: appState)
                        }
                        Button(TroveL10n.f("people.action.write_tag_fmt", fallback: "将姓名写入素材标签 (#%@)", person.displayLabel)) {
                            guard appState.isWritable else {
                                appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
                                return
                            }
                            faceEngine.writePersonTagToLibrary(pid: person.id, appState: appState)
                        }
                        .disabled(!appState.isWritable)
                        Divider()
                        Button(isHidden
                            ? TroveL10n.t("people.action.unhide", fallback: "恢复显示")
                            : TroveL10n.t("people.action.hide", fallback: "隐藏此人物"))
                        {
                            faceEngine.toggleHidden(pid: person.id, appState: appState)
                        }
                        Divider()
                        Button(TroveL10n.t("people.action.all_people", fallback: "返回全部人物")) {
                            appState.navigateToPeopleOverview()
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.secondary)
                            .frame(width: 26, height: 26)
                            .contentShape(Circle())
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help(TroveL10n.t("people.action.more", fallback: "更多人物操作"))
                    .accessibilityLabel(TroveL10n.t("people.action.more", fallback: "更多人物操作"))
                }
                .fixedSize()
            } else {
                HStack(spacing: 8) {
                    if faceEngine.isScanning {
                        ProgressView()
                            .controlSize(.mini)
                    }
                    Text(
                        faceEngine.isScanning
                            ? TroveL10n.t("people.scope.syncing", fallback: "正在同步人物信息…")
                            : TroveL10n.t("people.scope.unavailable", fallback: "人物信息正在更新")
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                    TroveGlassPillButton(
                        title: TroveL10n.t("people.action.all_people", fallback: "返回全部人物"),
                        systemImage: "person.2",
                        style: .subtle,
                        compact: true
                    ) {
                        appState.navigateToPeopleOverview()
                    }
                }
                .fixedSize()
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 36)
        .frame(maxWidth: max(240.0, availableWidth))
        .troveGlassCapsule(interactive: true)
        .sheet(item: $renamingPerson) { person in
            PersonRenameSheet(appState: appState, faceEngine: faceEngine, person: person)
        }
        .sheet(item: $mergingSource) { src in
            PersonMergeSheet(appState: appState, faceEngine: faceEngine, source: src)
        }
        .sheet(item: $detailPerson) { person in
            PersonFacesDetailSheet(
                appState: appState,
                faceEngine: faceEngine,
                person: person,
                onOpenItemInLightbox: { itemId in
                    detailPerson = nil
                    appState.openItemInLightboxFromPeople(itemId: itemId, highlightPersonId: person.id)
                }
            )
        }
    }
}
