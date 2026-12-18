import AppKit
import SwiftUI

// MARK: - Context-Aware Liquid Glass Shortcut Cheat Sheet Overlay (⌘/)

struct ShortcutCheatSheetOverlay: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var sheetRouter: SheetRouterStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(appState: AppState) {
        self.appState = appState
        self._sheetRouter = ObservedObject(wrappedValue: appState.sheetRouter)
    }
    @ViewState private var filterText: String = ""
    @FocusState private var searchFocused: Bool

    private enum ActiveFocusContext: Equatable {
        case moodboard
        case compareOrSurvey
        case lightboxStage(domain: AssetDomain)
        case audioStrip
        case mainWall

        var groupId: String {
            switch self {
            case .moodboard: return "moodboard"
            case .compareOrSurvey: return "compare"
            case .lightboxStage: return "stage"
            case .audioStrip: return "audio"
            case .mainWall: return "wall"
            }
        }

        var badgeTitle: String {
            switch self {
            case .moodboard:
                return TroveL10n.t("shortcuts.v095.focus.moodboard", fallback: "当前焦点：情绪板画布")
            case .compareOrSurvey:
                return TroveL10n.t("shortcuts.v095.focus.compare", fallback: "当前焦点：对比与联系表审片")
            case .lightboxStage(let domain):
                return TroveL10n.f("shortcuts.v095.focus.stage", fallback: "当前焦点：14 路舞台 · %@", domain.displayName)
            case .audioStrip:
                return TroveL10n.t("shortcuts.v095.focus.audio", fallback: "当前焦点：声波条带听审")
            case .mainWall:
                return TroveL10n.t("shortcuts.v095.focus.wall", fallback: "当前焦点：主素材墙")
            }
        }

        var icon: String {
            switch self {
            case .moodboard: return "rectangle.3.group"
            case .compareOrSurvey: return "rectangle.split.2x1"
            case .lightboxStage(let domain): return domain.sfSymbol
            case .audioStrip: return "waveform.path.ecg"
            case .mainWall: return "square.grid.2x2"
            }
        }
    }

    private struct ShortcutRow: Identifiable {
        let id: String
        let keys: String
        let action: String
        let searchTerms: String
        var onRun: ((AppState) -> Void)? = nil
    }

    private struct ShortcutGroup: Identifiable {
        let id: String
        let title: String
        let icon: String
        let isPinnedActive: Bool
        let rows: [ShortcutRow]
    }

    private func dismissCheatSheet(restoreFocus: Bool = true) {
        appState.showShortcutCheatSheet = false
        if restoreFocus {
            appState.restoreCanvasFocus()
        }
    }

    private var activeFocus: ActiveFocusContext {
        if appState.compareItemIndices != nil || appState.surveyItemIndices != nil {
            return .compareOrSurvey
        }
        if let lbIdx = appState.lightboxItemIdx {
            let ext = appState.libHandle?.itemBrief(itemIdx: lbIdx)?.ext ?? ""
            let domain = AssetTaxonomy.domain(forExt: ext)
            return .lightboxStage(domain: domain == .unknown ? .visual2d : domain)
        }
        if appState.scope == .moodboards {
            return .moodboard
        }
        if appState.lensState.resolvedLens == .audioStrip {
            return .audioStrip
        }
        return .mainWall
    }

    private func buildAllGroups(focus: ActiveFocusContext) -> [ShortcutGroup] {
        let wallGroup = ShortcutGroup(
            id: "wall",
            title: TroveL10n.t("shortcuts.v095.group.wall", fallback: "主墙浏览与快筛整理"),
            icon: "square.grid.2x2",
            isPinnedActive: focus.groupId == "wall",
            rows: [
                ShortcutRow(id: "w.qj", keys: "⌘K", action: TroveL10n.t("shortcuts.v095.w.qj", fallback: "行动优先指令板（归档 / 打标 / 情绪板 / 场景）"), searchTerms: "quickjump command palette k") { $0.openQuickJump(mode: .standard) },
                ShortcutRow(id: "w.file", keys: "M", action: TroveL10n.t("shortcuts.v095.w.file", fallback: "快捷归档选中素材至文件夹（⌥⏎ 移动）"), searchTerms: "move archive folder m") { $0.openQuickJump(mode: .quickFileFolder) },
                ShortcutRow(id: "w.tag", keys: "T", action: TroveL10n.t("shortcuts.v095.w.tag", fallback: "快捷为选中素材批量增删标签（⇧⏎ 连续多标）"), searchTerms: "tag label batch t") { $0.openQuickJump(mode: .quickTag) },
                ShortcutRow(id: "w.repeat", keys: ".", action: TroveL10n.t("shortcuts.v095.w.repeat", fallback: "一键重复上一次归档或打标操作"), searchTerms: "repeat last action again dot period") { _ = $0.repeatLastQuickAction() },
                ShortcutRow(id: "w.search", keys: "⌘F", action: TroveL10n.t("shortcuts.v095.w.search", fallback: "聚焦混合胶囊搜索并展开 DSL 语法引导卡"), searchTerms: "search dsl find f") { _ in NotificationCenter.default.post(name: .troveFocusSearchField, object: NSApp.keyWindow) },
                ShortcutRow(id: "w.sem", keys: "⇧⌘S", action: TroveL10n.t("shortcuts.v095.w.sem", fallback: "切换本地语义搜图"), searchTerms: "semantic wemm siglip ai") { $0.toggleSearchMode() },
                ShortcutRow(id: "w.nav", keys: "⌘[ / ⌘]", action: TroveL10n.t("shortcuts.v095.w.nav", fallback: "后退 / 前进导航历史（还原搜索、筛选与视角）"), searchTerms: "history back forward"),
                ShortcutRow(id: "w.triage", keys: "P / X / U", action: TroveL10n.t("shortcuts.v095.w.triage", fallback: "挑片标记：精选 / 淘汰 / 清除标记"), searchTerms: "triage pick reject unflag"),
                ShortcutRow(id: "w.star", keys: "0 – 5", action: TroveL10n.t("shortcuts.v095.w.star", fallback: "快速设置 0 至 5 星评分"), searchTerms: "rating star"),
                ShortcutRow(id: "w.shelf", keys: "B", action: TroveL10n.t("shortcuts.v095.w.shelf", fallback: "切换暂存架 / 放入选中素材"), searchTerms: "shelf drop tray b") { $0.showShelf.toggle() },
                ShortcutRow(id: "w.space", keys: "Space / ⌥Space", action: TroveL10n.t("shortcuts.v100.w.preview", fallback: "全屏灯箱舞台 (Space) / 系统快速查看 (⌥Space)"), searchTerms: "lightbox preview quicklook space"),
                ShortcutRow(id: "w.compare", keys: "C / N", action: TroveL10n.t("shortcuts.v095.w.compare", fallback: "并排对比 (C) / 联系表审片 (N)"), searchTerms: "compare survey contact sheet"),
                ShortcutRow(id: "w.stack", keys: "⌘G / ⇧⌘G", action: TroveL10n.t("shortcuts.v100.w.stack", fallback: "合并叠放组 (⌘G) / 拆散叠放组 (⇧⌘G)"), searchTerms: "stack group ungroup dissolve"),
                ShortcutRow(id: "w.layout", keys: "⌘1 – ⌘4", action: TroveL10n.t("shortcuts.v095.w.layout", fallback: "瀑布流 / 等格 / 水平等高 / 列表视图"), searchTerms: "layout masonry grid justified list"),
                ShortcutRow(id: "w.reveal", keys: "⌥⌘R / ⌥⌘C", action: TroveL10n.t("shortcuts.v100.w.reveal_copy", fallback: "在访达中显示 (⌥⌘R) / 复制文件路径 (⌥⌘C)"), searchTerms: "reveal finder path copy"),
                ShortcutRow(id: "w.trash", keys: "⌘⌫", action: TroveL10n.t("shortcuts.v100.w.trash", fallback: "移入废纸篓或从原位索引隐藏（默认二次确认）"), searchTerms: "delete trash hide remove"),
            ]
        )

        let audioGroup = ShortcutGroup(
            id: "audio",
            title: TroveL10n.t("shortcuts.v095.group.audio", fallback: "声波条带听审与音频舞台"),
            icon: "waveform.path.ecg",
            isPinnedActive: focus.groupId == "audio",
            rows: [
                ShortcutRow(id: "a.play", keys: "Space", action: TroveL10n.t("shortcuts.v095.a.play", fallback: "播放 / 暂停当前音轨试听"), searchTerms: "audio play pause"),
                ShortcutRow(id: "a.loop", keys: "L", action: TroveL10n.t("shortcuts.v095.a.loop", fallback: "切换无缝循环 / A-B 区间循环试听"), searchTerms: "loop ab repeat"),
                ShortcutRow(id: "a.scrub", keys: "← / →", action: TroveL10n.t("shortcuts.v095.a.scrub", fallback: "切换上一条 / 下一条音效或微调播放头"), searchTerms: "seek scrub prev next"),
                ShortcutRow(id: "a.pick", keys: "P / X", action: TroveL10n.t("shortcuts.v095.a.pick", fallback: "盲听快速标记精选 / 淘汰"), searchTerms: "triage audition"),
                ShortcutRow(id: "a.bpm", keys: "bpm>=120", action: TroveL10n.t("shortcuts.v095.a.bpm", fallback: "搜索框按 BPM、调式 key: 与响度 lufs<= 筛选"), searchTerms: "bpm key lufs dsl"),
            ]
        )

        let stageRows: [ShortcutRow] = {
            var base: [ShortcutRow] = [
                ShortcutRow(id: "s.nav", keys: "← / →", action: TroveL10n.t("shortcuts.v095.s.nav", fallback: "切换上一项 / 下一项素材"), searchTerms: "prev next"),
                ShortcutRow(id: "s.zoom", keys: "⌘+ / ⌘- / ⌘0", action: TroveL10n.t("shortcuts.v095.s.zoom", fallback: "缩放画面 / 适配窗口 / 100% 原始像素"), searchTerms: "zoom fit 100"),
                ShortcutRow(id: "s.triage", keys: "P / X / 1–5", action: TroveL10n.t("shortcuts.v095.s.triage", fallback: "全屏挑片精选、淘汰与星级评价"), searchTerms: "pick reject star"),
                ShortcutRow(id: "s.file_tag", keys: "M / T / .", action: TroveL10n.t("shortcuts.v095.s.file_tag", fallback: "快捷归档 (M)、快速打标 (T) 与重复上次操作 (.)"), searchTerms: "move folder tag repeat m t"),
                ShortcutRow(id: "s.softproof", keys: "⇧S", action: TroveL10n.t("shortcuts.v100.s.soft_proof", fallback: "切换 ColorSync 软打样与色域预警"), searchTerms: "soft proof gamut colorsync"),
                ShortcutRow(id: "s.probe", keys: "⇧O", action: TroveL10n.t("shortcuts.v100.s.optical_probe", fallback: "开启光学指针取色与像素探针"), searchTerms: "optical probe pixel color eyedropper"),
                ShortcutRow(id: "s.pinref", keys: "⇧R", action: TroveL10n.t("shortcuts.v100.s.pin_ref", fallback: "将当前画面钉选为对比参考图"), searchTerms: "pin reference compare"),
                ShortcutRow(id: "s.insp", keys: "⌥⌘I", action: TroveL10n.t("shortcuts.v095.s.insp", fallback: "展开或收起右侧检查器"), searchTerms: "inspector") { $0.toggleInspector() },
                ShortcutRow(id: "s.esc", keys: "Esc / Space", action: TroveL10n.t("shortcuts.v095.s.esc", fallback: "退出全屏舞台返回素材墙"), searchTerms: "close exit"),
            ]
            if case .lightboxStage(let domain) = focus {
                switch domain {
                case .motionVideo:
                    base.insert(contentsOf: [
                        ShortcutRow(id: "s.v.jkl", keys: "J / K / L", action: TroveL10n.t("shortcuts.v095.s.v_jkl", fallback: "剪辑台倒放 / 暂停 / 倍速播放"), searchTerms: "video jkl shuttle"),
                        ShortcutRow(id: "s.v.frame", keys: ", / .", action: TroveL10n.t("shortcuts.v095.s.v_frame", fallback: "逐帧后退 / 逐帧前进"), searchTerms: "frame step video"),
                        ShortcutRow(id: "s.v.io", keys: "I / O", action: TroveL10n.t("shortcuts.v095.s.v_io", fallback: "设置视频入点 (In) 与出点 (Out) 区间"), searchTerms: "in out range"),
                    ], at: 0)
                case .spatial3d:
                    base.insert(
                        ShortcutRow(id: "s.3d.orbit", keys: "R", action: TroveL10n.t("shortcuts.v100.s.3d_reset", fallback: "重置 3D 轨道相机与环境光视角（拖拽旋转模型）"), searchTerms: "3d orbit reset camera"),
                        at: 0
                    )
                case .typography:
                    base.insert(
                        ShortcutRow(id: "s.font.type", keys: "⌘+ / ⌘-", action: TroveL10n.t("shortcuts.v100.s.font_size", fallback: "实时调整字体试字样张字号与可变字重"), searchTerms: "font specimen variable"),
                        at: 0
                    )
                default:
                    base.insert(
                        ShortcutRow(id: "s.img.hud", keys: "I / G", action: TroveL10n.t("shortcuts.v095.s.img_hud", fallback: "切换参数浮层、辅助网格与原图细节检视"), searchTerms: "hud grid exif"),
                        at: 0
                    )
                }
            } else {
                base.append(
                    ShortcutRow(id: "s.v.jkl_gen", keys: "J / K / L · , / .", action: TroveL10n.t("shortcuts.v095.s.v_jkl_gen", fallback: "视频舞台倒放 / 暂停 / 倍速与逐帧步进"), searchTerms: "video jkl frame")
                )
            }
            return base
        }()

        let stageGroup = ShortcutGroup(
            id: "stage",
            title: TroveL10n.t("shortcuts.v095.group.stage", fallback: "14 路专业舞台与灯箱"),
            icon: "sparkles.tv",
            isPinnedActive: focus.groupId == "stage",
            rows: stageRows
        )

        let compareGroup = ShortcutGroup(
            id: "compare",
            title: TroveL10n.t("shortcuts.v095.group.compare", fallback: "对比审片与联系表"),
            icon: "rectangle.split.2x1",
            isPinnedActive: focus.groupId == "compare",
            rows: [
                ShortcutRow(id: "c.modes", keys: "1 – 5", action: TroveL10n.t("shortcuts.v100.c.modes", fallback: "切换并排 / 卷帘 / 叠影 / 网格及像素 ΔE00 差值热图 (5)"), searchTerms: "compare wipe diff deltae heatmap 5"),
                ShortcutRow(id: "c.winner", keys: "⇧P", action: TroveL10n.t("shortcuts.v100.c.pick_winner", fallback: "精选当前胜出图并自动淘汰其余候选"), searchTerms: "winner pick reject cull"),
                ShortcutRow(id: "c.pick", keys: "P / X / 1–5", action: TroveL10n.t("shortcuts.v095.c.pick", fallback: "直接为候选素材标记精选、淘汰与星级"), searchTerms: "pick reject rating"),
                ShortcutRow(id: "c.swap", keys: "Tab / ← / →", action: TroveL10n.t("shortcuts.v095.c.swap", fallback: "切换候选对比项或焦点卡片"), searchTerms: "switch candidate tab"),
                ShortcutRow(id: "c.esc", keys: "Esc", action: TroveL10n.t("shortcuts.v095.c.esc", fallback: "退出对比或联系表视图"), searchTerms: "close exit"),
            ]
        )

        let moodboardGroup = ShortcutGroup(
            id: "moodboard",
            title: TroveL10n.t("shortcuts.v095.group.moodboard", fallback: "情绪板 2.0 与悬浮参考板"),
            icon: "rectangle.3.group",
            isPinnedActive: focus.groupId == "moodboard",
            rows: [
                ShortcutRow(id: "m.pan", keys: "Space", action: TroveL10n.t("shortcuts.v100.m.pan", fallback: "按住空格拖拽平移无限画布，滚轮缩放视角"), searchTerms: "pan zoom canvas space"),
                ShortcutRow(id: "m.minimap", keys: "M", action: TroveL10n.t("shortcuts.v100.m.minimap", fallback: "显示或隐藏空间图集缩略小地图"), searchTerms: "atlas minimap overview map m"),
                ShortcutRow(id: "m.landmarks", keys: "⌥1 – ⌥9", action: TroveL10n.t("shortcuts.v100.m.landmarks", fallback: "飞跃至已钉选的画布地标视角"), searchTerms: "landmark pin viewport fly"),
                ShortcutRow(id: "m.undo", keys: "⌘Z / ⇧⌘Z", action: TroveL10n.t("shortcuts.v095.m.undo", fallback: "画布与悬浮参考板独立撤销 / 重做"), searchTerms: "undo redo"),
                ShortcutRow(id: "m.float", keys: "G / H / ⌥⌘P", action: TroveL10n.t("shortcuts.v095.m.float", fallback: "悬浮参考板：黑白明度检查 (G) / 水平镜像 (H) / 穿透解锁 (⌥⌘P)"), searchTerms: "grayscale flip floating pureref hotkey"),
            ]
        )

        let globalGroup = ShortcutGroup(
            id: "global",
            title: TroveL10n.t("shortcuts.v095.group.global", fallback: "全局工作区、批处理与隐私安全"),
            icon: "command",
            isPinnedActive: false,
            rows: [
                ShortcutRow(id: "g.libmgr", keys: "⌘L", action: TroveL10n.t("shortcuts.v100.g.libmgr", fallback: "打开资源库管理与切换面板"), searchTerms: "library manager switch l") { $0.openLibraryManager() },
                ShortcutRow(id: "g.viewopts", keys: "⌘J", action: TroveL10n.t("shortcuts.v100.g.viewopts", fallback: "打开视图、排序与工作台预设菜单"), searchTerms: "view options presets arrange j") { $0.sheetRouter.showViewOptions.toggle() },
                ShortcutRow(id: "g.insp", keys: "⌥⌘I", action: TroveL10n.t("shortcuts.v095.g.insp", fallback: "显示或隐藏右侧检查器"), searchTerms: "inspector") { $0.toggleInspector() },
                ShortcutRow(id: "g.filter", keys: "⇧⌘F", action: TroveL10n.t("shortcuts.v095.g.filter", fallback: "显示或隐藏顶部筛选条"), searchTerms: "filter bar") { $0.showFilterBar.toggle() },
                ShortcutRow(id: "g.export", keys: "⇧⌘E", action: TroveL10n.t("shortcuts.v100.g.export", fallback: "导出或转码所选素材…"), searchTerms: "export transcode e") { if !$0.selectedItemIndices.isEmpty { $0.openExportSheet() } },
                ShortcutRow(id: "g.rename", keys: "⇧⌘B", action: TroveL10n.t("shortcuts.v100.g.batch_rename", fallback: "批量重命名所选素材…"), searchTerms: "batch rename b") { if !$0.selectedItemIndices.isEmpty { $0.openBatchSheet(.batchRename) } },
                ShortcutRow(id: "g.dups", keys: "⇧⌘D", action: TroveL10n.t("shortcuts.v100.g.duplicates", fallback: "检测并清理重复素材…"), searchTerms: "duplicates dedup d") { $0.openBatchSheet(.duplicates) },
                ShortcutRow(id: "g.tags", keys: "⇧⌘T", action: TroveL10n.t("shortcuts.v100.g.tags", fallback: "打开全局标签管理器…"), searchTerms: "tag manager t") { $0.openBatchSheet(.tagManager) },
                ShortcutRow(id: "g.rules", keys: "⇧⌘R", action: TroveL10n.t("shortcuts.v100.g.rules", fallback: "打开自动归类规则…"), searchTerms: "smart rules automation r") { $0.showSmartRulesSheet = true },
                ShortcutRow(id: "g.boss", keys: "⇧⌘H", action: TroveL10n.t("shortcuts.v095.g.boss", fallback: "一键隐身遮罩（立即模糊整窗并静音）"), searchTerms: "privacy boss shield") { _ in PrivacyVaultController.shared.togglePrivacyShield() },
                ShortcutRow(id: "g.vault", keys: "⇧⌘L", action: TroveL10n.t("shortcuts.v095.g.vault", fallback: "立即锁定私密保险箱"), searchTerms: "vault lock"),
                ShortcutRow(id: "g.win", keys: "⇧⌘N", action: TroveL10n.t("shortcuts.v095.g.win", fallback: "新建独立资源库窗口"), searchTerms: "new window") { st in _ = WorkspaceWindowManager.shared.openNewWindow(libraryPath: st.libraryPath.isEmpty ? nil : st.libraryPath) },
                ShortcutRow(id: "g.undo", keys: "⌘Z / ⇧⌘Z", action: TroveL10n.t("shortcuts.v095.g.undo", fallback: "撤销 / 重做最近资产修改"), searchTerms: "undo redo"),
                ShortcutRow(id: "g.help", keys: "⌘/", action: TroveL10n.t("shortcuts.v095.g.help", fallback: "打开或关闭语境快捷键指南"), searchTerms: "shortcuts cheatsheet help"),
            ]
        )

        let ordered = [wallGroup, audioGroup, stageGroup, compareGroup, moodboardGroup, globalGroup]
        let pinned = ordered.filter(\.isPinnedActive)
        let rest = ordered.filter { !$0.isPinnedActive }
        return pinned + rest
    }

    private func filteredGroups(from groups: [ShortcutGroup]) -> [ShortcutGroup] {
        let q = filterText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return groups }
        let terms = q.split(separator: " ").map(String.init)
        return groups.compactMap { group in
            let titleLower = group.title.lowercased()
            let matchingRows = group.rows.filter { row in
                let hay = "\(titleLower) \(row.keys.lowercased()) \(row.action.lowercased()) \(row.searchTerms.lowercased())"
                return terms.allSatisfy { hay.contains($0) }
            }
            guard !matchingRows.isEmpty else { return nil }
            return ShortcutGroup(
                id: group.id,
                title: group.title,
                icon: group.icon,
                isPinnedActive: group.isPinnedActive,
                rows: matchingRows
            )
        }
    }

    var body: some View {
        let focus = activeFocus
        let groups = filteredGroups(from: buildAllGroups(focus: focus))

        ZStack {
            Button {
                dismissCheatSheet()
            } label: {
                TroveGlassTokens.panelShadow
                    .ignoresSafeArea()
            }
            .buttonStyle(.plain)
            .accessibilityHidden(true)

            VStack(spacing: 0) {
                headerSection(focus: focus)
                TroveGlassDivider()

                if groups.isEmpty {
                    TroveEmptyStateView(
                        TroveL10n.t("shortcuts.v095.empty.title", fallback: "未找到匹配的快捷键"),
                        systemImage: "keyboard",
                        description: Text(TroveL10n.t("shortcuts.v095.empty.desc", fallback: "请更换筛选词或清空搜索以查看全部快捷键。"))
                    )
                    .frame(maxWidth: .infinity, minHeight: 280)
                } else {
                    ScrollView {
                        LazyVGrid(
                            columns: [
                                GridItem(.adaptive(minimum: 260), spacing: 12, alignment: .top),
                            ],
                            spacing: 12
                        ) {
                            ForEach(groups) { group in
                                shortcutGroupCard(group)
                            }
                        }
                        .padding(16)
                    }
                    .frame(maxHeight: 460)
                    .troveSoftVerticalScrollEdges()
                }

                TroveGlassDivider()
                footerBar
            }
            .frame(maxWidth: 740)
            .trovePaletteSurface()
            .padding(24)
        }
        .onAppear {
            searchFocused = true
        }
        .troveOnKeyPress(.escape) {
            dismissCheatSheet()
            return .handled
        }
    }

    private func headerSection(focus: ActiveFocusContext) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "keyboard")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(Color.accentColor)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text(TroveL10n.t("shortcuts.v095.title", fallback: "语境快捷键指南"))
                        .font(.headline)
                        .foregroundStyle(.primary)

                    Label(focus.badgeTitle, systemImage: focus.icon)
                        .font(.caption2.weight(.semibold))
                        .lineLimit(1)
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.accentColor.opacity(0.13), in: Capsule())
                }

                Text(TroveL10n.t("shortcuts.v095.subtitle", fallback: "已自动置顶当前焦点工作台的高频快捷键"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 10)

            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                TextField(
                    TroveL10n.t("shortcuts.v095.filter_placeholder", fallback: "筛选快捷键…"),
                    text: $filterText
                )
                .textFieldStyle(.plain)
                .font(.callout)
                .focused($searchFocused)
                .troveNoFocusRing()
                .frame(minWidth: 60, idealWidth: 140, maxWidth: 140)
                if !filterText.isEmpty {
                    Button {
                        filterText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                    .help(TroveL10n.t("search.clear", fallback: "清空搜索"))
                    .accessibilityLabel(TroveL10n.t("search.clear", fallback: "清空搜索"))
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(
                TroveGlassTokens.recessedWellFill,
                in: RoundedRectangle(cornerRadius: TroveGlassTokens.chipRadius, style: .continuous)
            )
            .troveFocusHairline(isFocused: searchFocused, cornerRadius: TroveGlassTokens.chipRadius)

            TroveGlassIconButton(systemImage: "xmark", size: 24, iconSize: 11, isCircular: true) {
                dismissCheatSheet()
            }
            .help(TroveL10n.t("quickjump.hint.close", fallback: "Esc 关闭"))
            .accessibilityLabel(TroveL10n.t("common.close", fallback: "关闭"))
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
    }

    private func shortcutGroupCard(_ group: ShortcutGroup) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: group.icon)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(group.isPinnedActive ? Color.accentColor : Color.secondary)
                Text(group.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if group.isPinnedActive {
                    Text(TroveL10n.t("shortcuts.v095.pinned_badge", fallback: "当前置顶"))
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.accentColor.opacity(0.14), in: Capsule())
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                ForEach(group.rows) { row in
                    if let runAction = row.onRun, appState.libHandle != nil {
                        Button {
                            dismissCheatSheet(restoreFocus: false)
                            runAction(appState)
                        } label: {
                            HStack(alignment: .firstTextBaseline, spacing: 10) {
                                Text(row.keys)
                                    .font(.caption.weight(.semibold).monospaced())
                                    .foregroundStyle(group.isPinnedActive ? Color.accentColor : Color.primary)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(
                                        TroveGlassTokens.recessedWellFill,
                                        in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    )
                                    .fixedSize()

                                Text(row.action)
                                    .font(.caption)
                                    .foregroundStyle(.primary.opacity(0.84))
                                    .multilineTextAlignment(.leading)
                                    .fixedSize(horizontal: false, vertical: true)

                                Spacer(minLength: 4)

                                Image(systemName: "arrow.up.right")
                                    .font(.system(size: 9, weight: .semibold))
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.horizontal, 4)
                            .padding(.vertical, 2)
                            .contentShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .help(TroveL10n.t("shortcuts.v100.click_run_help", fallback: "点按直接执行此命令"))
                    } else {
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Text(row.keys)
                                .font(.caption.weight(.semibold).monospaced())
                                .foregroundStyle(group.isPinnedActive ? Color.accentColor : Color.primary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(
                                    TroveGlassTokens.recessedWellFill,
                                    in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                                )
                                .fixedSize()

                            Text(row.action)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)

                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 4)
                        .padding(.vertical, 2)
                    }
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            group.isPinnedActive ? Color.accentColor.opacity(0.06) : TroveGlassTokens.recessedWellFill.opacity(0.65),
            in: RoundedRectangle(cornerRadius: TroveGlassTokens.cardRadius, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: TroveGlassTokens.cardRadius, style: .continuous)
                .strokeBorder(
                    group.isPinnedActive ? Color.accentColor.opacity(0.32) : TroveGlassTokens.specularBorder,
                    lineWidth: group.isPinnedActive ? 1.0 : 0.6
                )
                .allowsHitTesting(false)
        )
    }

    private var footerBar: some View {
        HStack {
            Text(TroveL10n.t("shortcuts.v095.footer_hint", fallback: "在任意视图按 ⌘/ 随时唤起或关闭本指南"))
                .font(.caption2)
                .foregroundStyle(.tertiary)
            Spacer()
            Text(TroveL10n.t("quickjump.hint.close", fallback: "Esc 关闭"))
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 8)
        .troveGlassFooterDock()
    }
}
