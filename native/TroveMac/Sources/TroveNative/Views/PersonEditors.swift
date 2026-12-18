import AppKit
import Foundation
import SwiftUI

struct PersonAvatarView: View {
    let path: String?
    let size: CGFloat
    var cornerRadius: CGFloat? = 8
    var reloadToken: Int = 0
    @ViewState private var image: NSImage? = nil
    @ViewState private var loadedPath: String?
    @ViewState private var refreshNonce: Int = 0

    var body: some View {
        let displayImage: NSImage? = (loadedPath == path ? image : nil) ?? path.flatMap { p in
            p.isEmpty ? nil : PersonAvatarCache.shared.cachedImage(forPath: p)
        }

        let content = Group {
            if let img = displayImage {
                Image(nsImage: img)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                ZStack {
                    Color.primary.opacity(0.07)
                    Image(systemName: "person.fill")
                        .font(.system(size: max(10, size * 0.36)))
                        .foregroundStyle(.secondary.opacity(0.75))
                }
            }
        }
        .frame(width: size, height: size)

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
        .onReceive(PersonAvatarCache.shared.invalidationPublisher) { invalidatedPaths in
            if let path, !path.isEmpty, invalidatedPaths.contains(path) {
                refreshNonce &+= 1
            }
        }
        .task(id: "\(path ?? "")|\(reloadToken)|\(refreshNonce)") {
            guard let path, !path.isEmpty else {
                image = nil
                return
            }
            loadedPath = path
            image = PersonAvatarCache.shared.cachedImage(forPath: path)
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
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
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
                    Text(PeopleText.faces(person.n))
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
        .troveMotion(.easeOut(duration: 0.16), value: collision != nil)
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
        let existingRecord = appState.visiblePeopleCatalog.byID[col.existingPid]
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
                    Text(PeopleText.faces(col.existingFaceCount))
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
                .buttonStyle(.bordered)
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
        case .nameCollision(let existingPid, let existingName, _):
            guard let existingFaceCount = appState.visiblePeopleCatalog.byID[existingPid]?.n else {
                appState.showLockedVaultBlockedToast()
                return
            }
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
