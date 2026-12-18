import AppKit
import SwiftUI

// MARK: - Workspace Scene Presets Popover (v0.9.5)

struct WorkspacePresetsPopoverView: View {
    @ObservedObject var appState: AppState
    let isSidebarVisible: Bool
    var embeddedInHostPopover: Bool = false
    var onRequestDeletePreset: ((WorkspaceScenePreset) -> Void)? = nil
    let onDismiss: () -> Void

    @ViewState private var isCreatingCustom: Bool = false
    @ViewState private var draftName: String = ""
    @ViewState private var draftIcon: String = "square.grid.2x2"
    @ViewState private var hoveredPresetId: String? = nil

    private static let iconPalette: [String] = [
        "camera.aperture",
        "film.stack",
        "textformat.size",
        "waveform.path.ecg",
        "rectangle.inset.filled",
        "square.grid.2x2",
        "sparkles.rectangle.stack",
        "paintbrush.pointed",
        "cube.transparent",
        "book.pages",
        "wand.and.stars",
        "star.circle",
    ]

    private var builtInPresets: [WorkspaceScenePreset] {
        appState.workspacePresets.filter(\.builtIn)
    }

    private var customPresets: [WorkspaceScenePreset] {
        appState.workspacePresets.filter { !$0.builtIn }
    }

    private var canSaveDraft: Bool {
        !draftName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        Group {
            if embeddedInHostPopover {
                embeddedBody
            } else {
                standaloneBody
            }
        }
        .onAppear {
            appState.loadWorkspacePresetsForCurrentLibrary()
        }
        .troveOnKeyPress(.escape) {
            if isCreatingCustom {
                isCreatingCustom = false
                draftName = ""
            } else {
                onDismiss()
            }
            return .handled
        }
    }

    private var embeddedBody: some View {
        VStack(alignment: .leading, spacing: 10) {
            presetSection(
                title: TroveL10n.t("preset.v095.section.builtin", fallback: "内置工作台场景"),
                presets: builtInPresets,
                deletable: false
            )

            if !customPresets.isEmpty {
                TroveGlassDivider()
                presetSection(
                    title: TroveL10n.t("preset.v095.section.custom", fallback: "自定义场景"),
                    presets: customPresets,
                    deletable: true
                )
            }

            TroveGlassDivider()

            if isCreatingCustom {
                createCustomSceneForm
            } else {
                footerActions
            }
        }
    }

    private var standaloneBody: some View {
        VStack(alignment: .leading, spacing: 10) {
            headerBar

            TroveGlassDivider()

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    presetSection(
                        title: TroveL10n.t("preset.v095.section.builtin", fallback: "内置工作台场景"),
                        presets: builtInPresets,
                        deletable: false
                    )

                    if !customPresets.isEmpty {
                        TroveGlassDivider()
                        presetSection(
                            title: TroveL10n.t("preset.v095.section.custom", fallback: "自定义场景"),
                            presets: customPresets,
                            deletable: true
                        )
                    }
                }
                .padding(.vertical, 2)
            }
            .frame(maxHeight: 300)
            .troveSoftVerticalScrollEdges()

            TroveGlassDivider()

            if isCreatingCustom {
                createCustomSceneForm
            } else {
                footerActions
            }
        }
        .padding(14)
        .frame(width: 300)
        .troveGlassPanel(edge: .floating)
    }

    private var headerBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "rectangle.3.group.bubble.left")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color.accentColor)

            VStack(alignment: .leading, spacing: 2) {
                Text(TroveL10n.t("preset.v095.title", fallback: "工作台场景预设"))
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                Text(
                    appState.libraryKind == .eagleLegacy
                        ? TroveL10n.t("preset.v095.storage.local", fallback: "当前为 Eagle 旧库，自定义场景保存于本机偏好")
                        : TroveL10n.t("preset.v095.storage.library", fallback: "一键切换布局、专业视角、排序与边栏组合")
                )
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }

            Spacer(minLength: 4)
        }
    }

    private func presetSection(
        title: String,
        presets: [WorkspaceScenePreset],
        deletable: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 4)

            ForEach(presets) { preset in
                let isActive = appState.activeWorkspacePresetId == preset.id
                let isHovered = hoveredPresetId == preset.id
                HStack(spacing: 6) {
                    Button {
                        appState.applyWorkspacePreset(preset)
                        onDismiss()
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: preset.icon)
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(isActive ? Color.accentColor : Color.secondary)
                                .frame(width: 20, height: 20)

                            VStack(alignment: .leading, spacing: 1.5) {
                                Text(preset.name)
                                    .font(.callout.weight(isActive ? .semibold : .medium))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Text(presetSummary(preset))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }

                            Spacer(minLength: 4)

                            if isActive {
                                Image(systemName: "checkmark")
                                    .font(.caption.weight(.bold))
                                    .foregroundStyle(Color.accentColor)
                            }
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if deletable {
                        Button(role: .destructive) {
                            if let onRequestDeletePreset {
                                onRequestDeletePreset(preset)
                            } else {
                                _ = appState.deleteWorkspacePreset(id: preset.id)
                            }
                        } label: {
                            Image(systemName: "trash")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.secondary)
                                .frame(width: 24, height: 24)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .opacity(isHovered ? 1.0 : 0.45)
                        .help(TroveL10n.t("preset.v095.delete_help", fallback: "删除此自定义场景"))
                        .accessibilityLabel(TroveL10n.f("preset.v095.delete_a11y", fallback: "删除自定义场景 %@", preset.name))
                    }
                }
                .background(
                    isActive
                        ? TroveGlassTokens.rowSelectedFill
                        : (isHovered ? TroveGlassTokens.rowHoverFill : Color.clear),
                    in: RoundedRectangle(cornerRadius: TroveGlassTokens.chipRadius, style: .continuous)
                )
                .onHover { hovering in
                    hoveredPresetId = hovering ? preset.id : (hoveredPresetId == preset.id ? nil : hoveredPresetId)
                }
            }
        }
    }

    private var createCustomSceneForm: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(TroveL10n.t("preset.v095.save_current_title", fallback: "保存当前工作台为自定义场景"))
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            TroveGlassTextField(
                placeholder: TroveL10n.t("preset.v095.name_placeholder", fallback: "输入场景名称，如「商业精修」…"),
                text: $draftName,
                font: .callout,
                showsClearButton: true,
                autoFocusOnAppear: true,
                onSubmit: {
                    commitSavePreset()
                }
            )

            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: 6), spacing: 4) {
                ForEach(Self.iconPalette, id: \.self) { symbol in
                    let isPicked = draftIcon == symbol
                    Button {
                        draftIcon = symbol
                    } label: {
                        Image(systemName: symbol)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(isPicked ? Color.accentColor : Color.secondary)
                            .frame(maxWidth: .infinity)
                            .frame(height: 26)
                            .background(
                                isPicked ? Color.accentColor.opacity(0.16) : TroveGlassTokens.recessedWellFill,
                                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                            )
                            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(symbol)
                    .help(symbol)
                }
            }

            HStack(spacing: 8) {
                Button(TroveL10n.t("common.cancel", fallback: "取消")) {
                    isCreatingCustom = false
                    draftName = ""
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Spacer()

                Button(TroveL10n.t("preset.v095.save_btn", fallback: "保存场景")) {
                    commitSavePreset()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(!canSaveDraft)
            }
        }
        .padding(10)
        .background(
            TroveGlassTokens.recessedWellFill,
            in: RoundedRectangle(cornerRadius: TroveGlassTokens.controlRadius, style: .continuous)
        )
    }

    private var footerActions: some View {
        HStack(spacing: 8) {
            Button {
                draftName = ""
                draftIcon = appState.lensState.resolvedLens.sfSymbol
                isCreatingCustom = true
            } label: {
                Label(
                    TroveL10n.t("preset.v095.save_current_btn", fallback: "保存当前场景…"),
                    systemImage: "plus.circle"
                )
                .font(.caption.weight(.medium))
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
    }

    private func commitSavePreset() {
        guard canSaveDraft else { return }
        if appState.saveCurrentWorkspaceAsPreset(
            name: draftName,
            icon: draftIcon,
            showSidebar: isSidebarVisible
        ) != nil {
            draftName = ""
            isCreatingCustom = false
        }
    }

    private func presetSummary(_ preset: WorkspaceScenePreset) -> String {
        let lensLabel = WorkspaceLens(rawValue: preset.lens)?.displayName ?? preset.lens
        let layoutLabel: String = {
            switch preset.layoutMode.lowercased() {
            case "grid": return WallLayoutMode.grid.label
            case "justified": return WallLayoutMode.justified.label
            case "list": return WallLayoutMode.list.label
            default: return WallLayoutMode.masonry.label
            }
        }()
        let paneHint: String
        if !preset.showSidebar && !preset.showInspector {
            paneHint = TroveL10n.t("preset.v095.panes.zen", fallback: "纯净全画布")
        } else if !preset.showSidebar {
            paneHint = TroveL10n.t("preset.v095.panes.no_sidebar", fallback: "隐藏边栏")
        } else if !preset.showInspector {
            paneHint = TroveL10n.t("preset.v095.panes.no_inspector", fallback: "隐藏检查器")
        } else {
            paneHint = TroveL10n.t("preset.v095.panes.full", fallback: "双栏展开")
        }
        return "\(lensLabel) · \(layoutLabel) · \(paneHint)"
    }
}
