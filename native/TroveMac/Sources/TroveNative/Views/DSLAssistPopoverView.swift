import AppKit
import SwiftUI

// MARK: - Live Autocomplete & Liquid Glass DSL v3 Syntax Assist Card

struct DSLAssistPopoverView: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var searchDSL: SearchDSLStore
    @ObservedObject private var aiModels: AIModelManager
    @ObservedObject private var semanticEngine: SemanticSearchEngine
    let onDismiss: () -> Void

    init(appState: AppState, onDismiss: @escaping () -> Void) {
        self.appState = appState
        self._searchDSL = ObservedObject(wrappedValue: appState.searchDSL)
        self._aiModels = ObservedObject(wrappedValue: appState.aiModels)
        self._semanticEngine = ObservedObject(wrappedValue: appState.semanticEngine)
        self.onDismiss = onDismiss
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ViewState private var selectedCategory: DSLGuideCategory = .all

    private enum DSLGuideCategory: String, CaseIterable, Identifiable {
        case all
        case aiQuality
        case vlm
        case provenance
        case tech
        case dates

        var id: String { rawValue }

        var title: String {
            switch self {
            case .all: return TroveL10n.t("dsl.v095.cat.all", fallback: "全部语法")
            case .aiQuality: return TroveL10n.t("dsl.v095.cat.quality", fallback: "画质")
            case .vlm: return "VLM"
            case .provenance: return TroveL10n.t("dsl.v095.cat.provenance", fallback: "血缘与凭证")
            case .tech: return TroveL10n.t("dsl.v095.cat.tech", fallback: "速写与器材")
            case .dates: return TroveL10n.t("dsl.v095.cat.dates", fallback: "相对日期")
            }
        }
    }

    struct CompletionCandidate: Identifiable, Hashable {
        let id: String
        let token: String
        let label: String
        let detail: String
        let count: Int?
        let icon: String
        let tint: Color
    }

    private struct SyntaxSnippet: Identifiable {
        let id: String
        let category: DSLGuideCategory
        let token: String
        let label: String
        let icon: String
        let tint: Color
    }

    private static func trailingFragment(for raw: String) -> String {
        guard !raw.isEmpty, !(raw.last?.isWhitespace ?? false) else { return "" }
        let parts = AppState.splitSearchRawTokensPreservingQuotes(raw)
        return parts.last ?? ""
    }

    private var trailingFragment: String {
        Self.trailingFragment(for: appState.searchText)
    }

    private var isChineseUI: Bool {
        TroveL10n.activeLanguageCode.lowercased().hasPrefix("zh")
    }

    private var hybridDecomposition: (structured: [AppState.SearchDSLChipToken], freeText: String) {
        Self.decomposeHybridQuery(appState.searchText)
    }

    private var canUseSemanticFusion: Bool {
        appState.aiModels.isSemanticReady && appState.semanticEngine.indexedCount >= 2
    }

    /// Splits a unified query string into structured/negated DSL constraints and free natural-language terms
    /// so symbolic DSL filters and semantic search never cancel each other out.
    static func decomposeHybridQuery(_ raw: String) -> (structured: [AppState.SearchDSLChipToken], freeText: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return ([], "") }
        let normalized = trimmed.hasPrefix("~")
            ? String(trimmed.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
            : trimmed
        let allTokens = AppState.parseSearchDSLTokens(normalized)
        let structured = allTokens.filter(\.isStructuredOrNegated)
        let freeParts = allTokens.filter { !$0.isStructuredOrNegated }.map(\.value).filter { !$0.isEmpty }
        return (structured, freeParts.joined(separator: " "))
    }

    private var allSnippets: [SyntaxSnippet] {
        Self.defaultSnippets(isChineseUI: isChineseUI)
    }

    private static func defaultSnippets(isChineseUI: Bool) -> [SyntaxSnippet] {
        var list: [SyntaxSnippet] = [
            // AI Quality
            SyntaxSnippet(id: "q.aes", category: .aiQuality, token: "aesthetic>=0.8", label: TroveL10n.t("dsl.v095.snip.aesthetic", fallback: "高美学评分"), icon: "sparkles", tint: .purple),
            SyntaxSnippet(id: "q.sharp", category: .aiQuality, token: "sharp>=0.7", label: TroveL10n.t("dsl.v095.snip.sharp", fallback: "高锐度清晰"), icon: "viewfinder", tint: .blue),
            SyntaxSnippet(id: "q.blur", category: .aiQuality, token: "blur<=0.2", label: TroveL10n.t("dsl.v095.snip.blur_low", fallback: "低模糊度"), icon: "camera.filters", tint: .teal),
            SyntaxSnippet(id: "q.isblur", category: .aiQuality, token: "-is:blur", label: TroveL10n.t("dsl.v095.snip.not_blur", fallback: "排除模糊"), icon: "eye.slash", tint: .orange),
            SyntaxSnippet(id: "q.eyes", category: .aiQuality, token: "-is:eyesclosed", label: TroveL10n.t("dsl.v095.snip.not_eyes", fallback: "排除闭眼"), icon: "eye", tint: .orange),
            SyntaxSnippet(id: "q.util", category: .aiQuality, token: "-is:utility", label: TroveL10n.t("dsl.v095.snip.not_utility", fallback: "排除功能杂图"), icon: "rectangle.on.rectangle.slash", tint: .orange),

            // VLM Semantics
            SyntaxSnippet(id: "v.vlm", category: .vlm, token: "vlm:", label: TroveL10n.t("dsl.v095.snip.vlm", fallback: "VLM 描述词"), icon: "text.bubble", tint: .indigo),
            SyntaxSnippet(id: "v.style", category: .vlm, token: "style:", label: TroveL10n.t("dsl.v095.snip.style", fallback: "视觉风格"), icon: "paintbrush.pointed", tint: .pink),
            SyntaxSnippet(id: "v.light", category: .vlm, token: "lighting:", label: TroveL10n.t("dsl.v095.snip.lighting", fallback: "布光方式"), icon: "sun.max", tint: .yellow),
            SyntaxSnippet(id: "v.mood", category: .vlm, token: "mood:", label: TroveL10n.t("dsl.v095.snip.mood", fallback: "情绪氛围"), icon: "theatermasks", tint: .mint),

            // Provenance & Graph
            SyntaxSnippet(id: "p.link", category: .provenance, token: "link:", label: TroveL10n.t("dsl.v095.snip.link", fallback: "血缘关联类型"), icon: "link", tint: .cyan),
            SyntaxSnippet(id: "p.haslinks", category: .provenance, token: "has:links", label: TroveL10n.t("dsl.v095.snip.has_links", fallback: "含血缘关联"), icon: "point.3.connected.trianglepath.dotted", tint: .cyan),
            SyntaxSnippet(id: "p.hasrevs", category: .provenance, token: "has:revisions", label: TroveL10n.t("dsl.v095.snip.has_revs", fallback: "含历史版本"), icon: "clock.arrow.circlepath", tint: .blue),
            SyntaxSnippet(id: "p.revs", category: .provenance, token: "revs>=2", label: TroveL10n.t("dsl.v095.snip.revs_ge", fallback: "版本数 ≥ 2"), icon: "square.stack.3d.down.right", tint: .blue),
            SyntaxSnippet(id: "p.c2pa_cam", category: .provenance, token: "c2pa:camera", label: TroveL10n.t("dsl.v095.snip.c2pa_camera", fallback: "C2PA 相机实拍"), icon: "checkmark.seal.fill", tint: .green),
            SyntaxSnippet(id: "p.c2pa_ai", category: .provenance, token: "c2pa:ai_generated", label: TroveL10n.t("dsl.v095.snip.c2pa_ai", fallback: "C2PA AI 生成"), icon: "wand.and.stars", tint: .purple),

            // Technical & Shorthands
            SyntaxSnippet(id: "t.cam", category: .tech, token: "cam:", label: TroveL10n.t("dsl.v095.snip.cam", fallback: "相机型号"), icon: "camera", tint: .secondary),
            SyntaxSnippet(id: "t.bpm", category: .tech, token: "bpm>=120", label: TroveL10n.t("dsl.v095.snip.bpm", fallback: "音乐速度 BPM"), icon: "metronome", tint: .teal),
            SyntaxSnippet(id: "t.tag", category: .tech, token: "#", label: TroveL10n.t("dsl.v095.snip.hash_tag", fallback: "标签速写 (#)"), icon: "number", tint: .accentColor),
            SyntaxSnippet(id: "t.person", category: .tech, token: "@", label: TroveL10n.t("dsl.v095.snip.at_person", fallback: "人物速写 (@)"), icon: "person", tint: .accentColor),
        ]

        // Bilingual relative dates
        if isChineseUI {
            list.append(contentsOf: [
                SyntaxSnippet(id: "d.today", category: .dates, token: "btime:今天", label: "today", icon: "calendar", tint: .blue),
                SyntaxSnippet(id: "d.yest", category: .dates, token: "btime:昨天", label: "yesterday", icon: "calendar", tint: .blue),
                SyntaxSnippet(id: "d.week", category: .dates, token: "btime:本周", label: "thisweek", icon: "calendar", tint: .blue),
                SyntaxSnippet(id: "d.month", category: .dates, token: "btime:本月", label: "thismonth", icon: "calendar", tint: .blue),
                SyntaxSnippet(id: "d.year", category: .dates, token: "btime:今年", label: "thisyear", icon: "calendar", tint: .blue),
                SyntaxSnippet(id: "d.7d", category: .dates, token: "btime:最近7天", label: "last7d", icon: "clock", tint: .teal),
                SyntaxSnippet(id: "d.30d", category: .dates, token: "btime:最近30天", label: "last30d", icon: "clock", tint: .teal),
            ])
        } else {
            list.append(contentsOf: [
                SyntaxSnippet(id: "d.today", category: .dates, token: "btime:today", label: "Today", icon: "calendar", tint: .blue),
                SyntaxSnippet(id: "d.yest", category: .dates, token: "btime:yesterday", label: "Yesterday", icon: "calendar", tint: .blue),
                SyntaxSnippet(id: "d.week", category: .dates, token: "btime:thisweek", label: "This Week", icon: "calendar", tint: .blue),
                SyntaxSnippet(id: "d.month", category: .dates, token: "btime:thismonth", label: "This Month", icon: "calendar", tint: .blue),
                SyntaxSnippet(id: "d.year", category: .dates, token: "btime:thisyear", label: "This Year", icon: "calendar", tint: .blue),
                SyntaxSnippet(id: "d.7d", category: .dates, token: "btime:last7d", label: "Last 7 Days", icon: "clock", tint: .teal),
                SyntaxSnippet(id: "d.30d", category: .dates, token: "btime:last30d", label: "Last 30 Days", icon: "clock", tint: .teal),
            ])
        }
        return list
    }

    private var liveCompletions: [CompletionCandidate] {
        Self.liveCompletionCandidates(for: appState)
    }

    @MainActor
    static func liveCompletionTokens(for appState: AppState) -> [String] {
        liveCompletionCandidates(for: appState).map(\.token)
    }

    @MainActor
    static func liveCompletionCandidates(for appState: AppState) -> [CompletionCandidate] {
        let isChineseUI = TroveL10n.activeLanguageCode.lowercased().hasPrefix("zh")
        let allSnippets = defaultSnippets(isChineseUI: isChineseUI)
        let frag = trailingFragment(for: appState.searchText)
        guard !frag.isEmpty else { return [] }
        var negPrefix = ""
        var work = frag
        if work.hasPrefix("-") {
            negPrefix = "-"
            work = String(work.dropFirst())
        }
        let low = work.lowercased()

        // 1. Tag shorthand `#...` or `tag:...`
        if work.hasPrefix("#") || low.hasPrefix("tag:") {
            let isHash = work.hasPrefix("#")
            let needle = String(work.dropFirst(isHash ? 1 : 4)).lowercased()
            let hits = appState.tags
                .filter { needle.isEmpty || $0.name.lowercased().contains(needle) }
                .prefix(8)
            return hits.map { tag in
                let formattedVal = isHash ? AppState.quoteQueryValue(tag.name) : AppState.quoteQueryValue(tag.name)
                let tok = isHash ? "\(negPrefix)#\(formattedVal)" : "\(negPrefix)tag:\(formattedVal)"
                return CompletionCandidate(
                    id: "tag.\(tag.name)",
                    token: tok,
                    label: "#\(tag.name)",
                    detail: TroveL10n.t("quickjump.sub.tag", fallback: "标签"),
                    count: tag.count,
                    icon: "number",
                    tint: .accentColor
                )
            }
        }

        // 2. Person shorthand `@...` or `person:...`
        if work.hasPrefix("@") || low.hasPrefix("person:") {
            let isAt = work.hasPrefix("@")
            let needle = String(work.dropFirst(isAt ? 1 : 7)).lowercased()
            let livePeople = appState.faceEngine
                .visiblePeople { appState.isItemHiddenInLockedVault(itemId: $0) }
                .filter { !($0.hidden ?? false) && $0.n > 0 }
            if !livePeople.isEmpty {
                return livePeople
                    .filter { needle.isEmpty || $0.displayLabel.lowercased().contains(needle) }
                    .prefix(8)
                    .map { p in
                        let qv = AppState.quoteQueryValue(p.displayLabel)
                        let tok = isAt ? "\(negPrefix)@\(qv)" : "\(negPrefix)person:\(qv)"
                        return CompletionCandidate(
                            id: "ppl.\(p.id)",
                            token: tok,
                            label: "@\(p.displayLabel)",
                            detail: TroveL10n.t("scope.people", fallback: "人物"),
                            count: p.n,
                            icon: "person",
                            tint: .accentColor
                        )
                    }
            }
            return appState.currentFacets.peopleCounts
                .filter { needle.isEmpty || $0.label.lowercased().contains(needle) }
                .prefix(8)
                .map { p in
                    let qv = AppState.quoteQueryValue(p.label)
                    let tok = isAt ? "\(negPrefix)@\(qv)" : "\(negPrefix)person:\(qv)"
                    return CompletionCandidate(
                        id: "pplf.\(p.key)",
                        token: tok,
                        label: "@\(p.label)",
                        detail: TroveL10n.t("scope.people", fallback: "人物"),
                        count: p.count,
                        icon: "person",
                        tint: .accentColor
                    )
                }
        }

        // 3. Folder completion `folder:...` (strictly excludes locked Private Vault folders)
        if low.hasPrefix("folder:") {
            let needle = String(work.dropFirst(7)).lowercased()
            let hiddenVaultIds = appState.privacyVault.hiddenFolderIds(
                folderTree: appState.folderTree,
                libraryKey: appState.currentVaultLibraryKey
            )
            return appState.flatFolders
                .filter { !hiddenVaultIds.contains($0.id) && (needle.isEmpty || $0.name.lowercased().contains(needle)) }
                .prefix(8)
                .map { f in
                    CompletionCandidate(
                        id: "fld.\(f.id)",
                        token: "\(negPrefix)folder:\(AppState.quoteQueryValue(f.name))",
                        label: f.name,
                        detail: TroveL10n.t("model.cond.prop.folders", fallback: "文件夹"),
                        count: f.count,
                        icon: "folder.fill",
                        tint: .accentColor
                    )
                }
        }

        // 4. Camera completion `cam:...` or `camera:...`
        if low.hasPrefix("cam:") || low.hasPrefix("camera:") {
            let prefixLen = low.hasPrefix("camera:") ? 7 : 4
            let rawNeedle = String(work.dropFirst(prefixLen)).trimmingCharacters(in: .whitespacesAndNewlines)
            let needle = rawNeedle.lowercased()
            let commonCameras = [
                "Sony", "Canon", "Nikon", "Fujifilm", "Leica",
                "Hasselblad", "Ricoh", "iPhone", "ARRI", "RED",
            ]
            var results: [CompletionCandidate] = commonCameras
                .filter { needle.isEmpty || $0.lowercased().contains(needle) }
                .prefix(8)
                .map { brand in
                    CompletionCandidate(
                        id: "cam.\(brand.lowercased())",
                        token: "\(negPrefix)cam:\(AppState.quoteQueryValue(brand))",
                        label: brand,
                        detail: TroveL10n.t("model.cond.prop.camera", fallback: "相机"),
                        count: nil,
                        icon: "camera",
                        tint: .secondary
                    )
                }
            if !rawNeedle.isEmpty && !results.contains(where: { $0.label.lowercased() == needle }) {
                results.insert(
                    CompletionCandidate(
                        id: "cam.custom.\(needle)",
                        token: "\(negPrefix)cam:\(AppState.quoteQueryValue(rawNeedle))",
                        label: rawNeedle,
                        detail: TroveL10n.t("model.cond.prop.camera", fallback: "相机"),
                        count: nil,
                        icon: "camera",
                        tint: .accentColor
                    ),
                    at: 0
                )
            }
            return results
        }

        // 5. Extension / Format completion `ext:` / `type:`
        if low.hasPrefix("ext:") || low.hasPrefix("type:") {
            let prefixLen = low.hasPrefix("type:") ? 5 : 4
            let needle = String(work.dropFirst(prefixLen)).lowercased()
            return appState.exts
                .filter { needle.isEmpty || $0.ext.lowercased().contains(needle) }
                .prefix(8)
                .map { e in
                    CompletionCandidate(
                        id: "ext.\(e.ext)",
                        token: "\(negPrefix)ext:\(e.ext.lowercased())",
                        label: e.ext.uppercased(),
                        detail: TroveL10n.t("model.cond.prop.type", fallback: "类型 / 扩展名"),
                        count: e.count,
                        icon: TroveFormat.sfSymbol(forExt: e.ext),
                        tint: .secondary
                    )
                }
        }

        // 6. C2PA completion `c2pa:...`
        if low.hasPrefix("c2pa:") {
            let needle = String(work.dropFirst(5)).lowercased()
            let opts: [(String, String, Color)] = [
                ("camera", TroveL10n.t("models.v095.enum.c2pa.camera", fallback: "相机实拍 (Camera)"), .green),
                ("ai_generated", TroveL10n.t("models.v095.enum.c2pa.ai_generated", fallback: "AI 生成 (AI Generated)"), .purple),
                ("edited", TroveL10n.t("models.v095.enum.c2pa.edited", fallback: "后期编辑 (Edited)"), .blue),
                ("unknown", TroveL10n.t("models.v095.enum.c2pa.unknown", fallback: "其他签名来源 (Unknown)"), .secondary),
                ("none", TroveL10n.t("models.v095.enum.c2pa.none", fallback: "无 C2PA 凭证"), .orange),
            ]
            return opts.filter { needle.isEmpty || $0.0.contains(needle) || $0.1.lowercased().contains(needle) }
                .map { (val, lbl, col) in
                    CompletionCandidate(
                        id: "c2pa.\(val)",
                        token: "\(negPrefix)c2pa:\(val)",
                        label: "c2pa:\(val)",
                        detail: lbl,
                        count: nil,
                        icon: "checkmark.seal.fill",
                        tint: col
                    )
                }
        }

        // 7. Link kind completion `link:...`
        if low.hasPrefix("link:") {
            let needle = String(work.dropFirst(5)).lowercased()
            return SmartFolderConditionRule.linkKindOptions
                .filter { needle.isEmpty || $0.value.contains(needle) || $0.label.lowercased().contains(needle) }
                .map { opt in
                    CompletionCandidate(
                        id: "link.\(opt.value)",
                        token: "\(negPrefix)link:\(opt.value)",
                        label: "link:\(opt.value)",
                        detail: opt.label,
                        count: nil,
                        icon: "link",
                        tint: .cyan
                    )
                }
        }

        // 8. `has:...`
        if low.hasPrefix("has:") {
            let needle = String(work.dropFirst(4)).lowercased()
            let opts: [(String, String)] = [
                ("links", TroveL10n.t("dsl.v095.snip.has_links", fallback: "含血缘关联")),
                ("revisions", TroveL10n.t("dsl.v095.snip.has_revs", fallback: "含历史版本")),
                ("c2pa", TroveL10n.t("dsl.v095.has.c2pa", fallback: "含 C2PA 内容凭证")),
                ("prompt", TroveL10n.t("dsl.v095.has.prompt", fallback: "含 AI 提示词")),
                ("gps", TroveL10n.t("models.s2.prop.has_gps", fallback: "含 GPS 定位")),
                ("audio", TroveL10n.t("models.s2.prop.has_audio", fallback: "包含音轨")),
            ]
            return opts.filter { needle.isEmpty || $0.0.contains(needle) }
                .map { (val, lbl) in
                    CompletionCandidate(
                        id: "has.\(val)",
                        token: "\(negPrefix)has:\(val)",
                        label: "has:\(val)",
                        detail: lbl,
                        count: nil,
                        icon: "checkmark.circle",
                        tint: .teal
                    )
                }
        }

        // 9. `is:...`
        if low.hasPrefix("is:") {
            let needle = String(work.dropFirst(3)).lowercased()
            let opts: [(String, String)] = [
                ("blur", TroveL10n.t("dsl.v095.is.blur", fallback: "模糊画面")),
                ("eyesclosed", TroveL10n.t("dsl.v095.is.eyesclosed", fallback: "闭眼人像")),
                ("utility", TroveL10n.t("dsl.v095.is.utility", fallback: "功能性杂图 / 截屏")),
                ("hdr", "HDR"),
                ("raw", "Camera RAW"),
            ]
            return opts.filter { needle.isEmpty || $0.0.contains(needle) }
                .map { (val, lbl) in
                    CompletionCandidate(
                        id: "is.\(val)",
                        token: "\(negPrefix)is:\(val)",
                        label: "is:\(val)",
                        detail: lbl,
                        count: nil,
                        icon: "sparkles",
                        tint: .orange
                    )
                }
        }

        // 10. Date fields `btime:` / `mtime:` / `taken:` / `date:`
        let datePrefixes = ["btime:", "mtime:", "taken:", "date:", "created:", "modified:"]
        if let matchedDatePrefix = datePrefixes.first(where: { low.hasPrefix($0) }) {
            let needle = String(work.dropFirst(matchedDatePrefix.count)).lowercased()
            let relDates: [(en: String, zh: String)] = [
                ("today", "今天"),
                ("yesterday", "昨天"),
                ("thisweek", "本周"),
                ("thismonth", "本月"),
                ("thisyear", "今年"),
                ("last7d", "最近7天"),
                ("last30d", "最近30天"),
            ]
            return relDates.filter { needle.isEmpty || $0.en.contains(needle) || $0.zh.contains(needle) }
                .map { pair in
                    let val = isChineseUI ? pair.zh : pair.en
                    return CompletionCandidate(
                        id: "dt.\(matchedDatePrefix).\(pair.en)",
                        token: "\(negPrefix)\(matchedDatePrefix)\(val)",
                        label: "\(matchedDatePrefix)\(val)",
                        detail: isChineseUI ? pair.en : pair.zh,
                        count: nil,
                        icon: "calendar",
                        tint: .blue
                    )
                }
        }

        // 11. General prefix match against DSL snippets + top matching tags
        var results: [CompletionCandidate] = []
        for snip in allSnippets {
            if snip.token.lowercased().contains(low) || snip.label.lowercased().contains(low) {
                results.append(CompletionCandidate(
                    id: "snip.\(snip.id)",
                    token: "\(negPrefix)\(snip.token)",
                    label: snip.token,
                    detail: snip.label,
                    count: nil,
                    icon: snip.icon,
                    tint: snip.tint
                ))
            }
            if results.count >= 6 { break }
        }
        if low.count >= 1 {
            for tag in appState.tags where tag.name.lowercased().contains(low) {
                results.append(CompletionCandidate(
                    id: "qtag.\(tag.name)",
                    token: "\(negPrefix)#\(AppState.quoteQueryValue(tag.name))",
                    label: "#\(tag.name)",
                    detail: TroveL10n.t("quickjump.sub.tag", fallback: "标签"),
                    count: tag.count,
                    icon: "number",
                    tint: .accentColor
                ))
                if results.count >= 10 { break }
            }
        }
        return results
    }

    private var filteredSnippets: [SyntaxSnippet] {
        if selectedCategory == .all {
            return allSnippets
        }
        return allSnippets.filter { $0.category == selectedCategory }
    }

    var body: some View {
        let completions = liveCompletions
        let recents = appState.recentSearches
        let animOn = appState.displayOptions.enableAnimations

        VStack(alignment: .leading, spacing: 10) {
            // Header
            HStack(spacing: 8) {
                Image(systemName: "text.magnifyingglass")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                Text(TroveL10n.t("dsl.v095.title", fallback: "搜索语法引导与实时补全"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                Spacer()
                Text(TroveL10n.t("dsl.v095.negate_tip", fallback: "前加 - 排除"))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .padding(.trailing, 4)
                TroveGlassIconButton(systemImage: "xmark", size: 24, iconSize: 9.5, iconWeight: .semibold, isCircular: true) {
                    onDismiss()
                }
                .help(TroveL10n.t("common.close", fallback: "关闭"))
                .accessibilityLabel(TroveL10n.t("dsl.v095.close_a11y", fallback: "关闭搜索语法引导"))
            }

            // Unified Hybrid Search Status Banner (Symbolic DSL + Semantic Fusion co-exist)
            if canUseSemanticFusion || !hybridDecomposition.structured.isEmpty {
                hybridSearchBanner
            }

            // Live Autocomplete Matches (with live counts + Contract D keyboard navigation)
            if !completions.isEmpty {
                let activeIdx = max(0, min(searchDSL.selectedCompletionIndex, completions.count - 1))
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(TroveL10n.t("dsl.v095.live_matches", fallback: "实时匹配补全"))
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(TroveL10n.t("dsl.v100.kbd_nav_hint", fallback: "↑↓ 选择 · Tab / ↩ 补全"))
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.tertiary)
                    }

                    ScrollViewReader { proxy in
                        ScrollView {
                            VStack(spacing: 2) {
                                ForEach(Array(completions.enumerated()), id: \.element.id) { idx, item in
                                    let isKeyboardSelected = (idx == activeIdx)
                                    Button {
                                        searchDSL.selectedCompletionIndex = idx
                                        applyCompletion(item.token)
                                    } label: {
                                        HStack(spacing: 8) {
                                            Image(systemName: item.icon)
                                                .font(.system(size: 11, weight: .medium))
                                                .foregroundStyle(item.tint)
                                                .frame(width: 16)
                                            Text(item.label)
                                                .font(.caption.weight(.medium).monospaced())
                                                .foregroundStyle(.primary)
                                                .lineLimit(1)
                                            Text(item.detail)
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                            Spacer(minLength: 4)
                                            if let cnt = item.count {
                                                Text(TroveFormat.count(cnt))
                                                    .font(.caption2.monospacedDigit())
                                                    .foregroundStyle(.secondary)
                                                    .padding(.horizontal, 6)
                                                    .padding(.vertical, 2)
                                                    .background(TroveGlassTokens.recessedWellFill, in: Capsule())
                                            }
                                            if isKeyboardSelected {
                                                Text("↩")
                                                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                                    .foregroundStyle(Color.accentColor)
                                                    .padding(.horizontal, 5)
                                                    .padding(.vertical, 1)
                                                    .background(Color.accentColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                                            }
                                        }
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 6)
                                        .background(
                                            isKeyboardSelected
                                                ? Color.accentColor.opacity(0.15)
                                                : TroveGlassTokens.recessedWellFill.opacity(0.6),
                                            in: RoundedRectangle(cornerRadius: TroveGlassTokens.chipRadius, style: .continuous)
                                        )
                                        .overlay(
                                            RoundedRectangle(cornerRadius: TroveGlassTokens.chipRadius, style: .continuous)
                                                .strokeBorder(
                                                    isKeyboardSelected ? Color.accentColor.opacity(0.45) : Color.clear,
                                                    lineWidth: 0.8
                                                )
                                                .allowsHitTesting(false)
                                        )
                                        .contentShape(Rectangle())
                                    }
                                    .id(item.id)
                                    .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
                                }
                            }
                        }
                        .frame(maxHeight: 178)
                        .onAppear {
                            searchDSL.liveCompletionCount = completions.count
                        }
                        .troveOnChange(of: searchDSL.searchText) { _, _ in
                            let freshCount = Self.liveCompletionCandidates(for: appState).count
                            searchDSL.liveCompletionCount = freshCount
                            searchDSL.selectedCompletionIndex = 0
                        }
                        .troveOnChange(of: searchDSL.selectedCompletionIndex) { _, nextIdx in
                            let live = Self.liveCompletionCandidates(for: appState)
                            searchDSL.liveCompletionCount = live.count
                            guard !live.isEmpty else { return }
                            let safe = max(0, min(nextIdx, live.count - 1))
                            proxy.scrollTo(live[safe].id, anchor: .center)
                        }
                    }
                }

                TroveGlassDivider()
            }

            // Recent Searches (Last 8 per Library)
            if !recents.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(TroveL10n.f("dsl.v095.recent_title", fallback: "本库最近搜索 (%lld)", recents.count))
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button(TroveL10n.t("action.clear", fallback: "清除")) {
                            appState.clearRecentSearches()
                        }
                        .buttonStyle(.plain)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    }

                    FlowLayout(spacing: 6, lineSpacing: 6) {
                        ForEach(recents, id: \.self) { recent in
                            HStack(spacing: 4) {
                                Button {
                                    appState.applyRecentSearch(recent)
                                    onDismiss()
                                } label: {
                                    Label(recent, systemImage: "clock.arrow.circlepath")
                                        .font(.caption2.weight(.medium))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                }
                                .buttonStyle(.plain)

                                Button {
                                    appState.removeRecentSearch(recent)
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.caption2.weight(.bold))
                                        .foregroundStyle(.tertiary)
                                }
                                .buttonStyle(.plain)
                                .help(TroveL10n.f("dsl.v095.remove_recent_a11y", fallback: "删除最近搜索 %@", recent))
                                .accessibilityLabel(TroveL10n.f("dsl.v095.remove_recent_a11y", fallback: "删除最近搜索 %@", recent))
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(TroveGlassTokens.recessedWellFill, in: Capsule())
                        }
                    }
                }

                TroveGlassDivider()
            }

            // Category Filter Pills
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(DSLGuideCategory.allCases) { cat in
                        let isSel = selectedCategory == cat
                        Button {
                            troveWithAnimation(enabled: animOn, reduceMotion: reduceMotion, TroveMotion.selection) {
                                selectedCategory = cat
                            }
                        } label: {
                            Text(cat.title)
                                .font(.caption2.weight(isSel ? .semibold : .regular))
                                .foregroundStyle(isSel ? Color.accentColor : Color.secondary)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(
                                    isSel ? TroveGlassTokens.rowSelectedFill : Color.clear,
                                    in: Capsule()
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            // Categorized DSL v3 Quick-Insert Chips
            ScrollView {
                FlowLayout(spacing: 6, lineSpacing: 6) {
                    ForEach(filteredSnippets) { snip in
                        Button {
                            insertSnippet(snip.token)
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: snip.icon)
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(snip.tint)
                                Text(snip.token)
                                    .font(.caption2.weight(.semibold).monospaced())
                                    .foregroundStyle(.primary)
                                Text(snip.label)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(TroveGlassTokens.recessedWellFill, in: Capsule())
                            .contentShape(Capsule())
                        }
                        .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
                        .help(TroveL10n.f("dsl.v095.insert_tip", fallback: "点按插入条件 %@", snip.token))
                    }
                }
                .padding(.vertical, 2)
            }
            .frame(maxHeight: 168)
        }
        .padding(12)
        .frame(width: 472)
        .troveGlassRoundedRect(cornerRadius: TroveGlassTokens.popoverRadius)
        .overlay(
            RoundedRectangle(cornerRadius: TroveGlassTokens.popoverRadius, style: .continuous)
                .strokeBorder(TroveGlassTokens.specularBorder, lineWidth: 0.7)
                .allowsHitTesting(false)
        )
        .shadow(color: TroveGlassTokens.panelShadow, radius: 18, y: 8)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(TroveL10n.t("dsl.v095.title", fallback: "搜索语法引导与实时补全"))
    }

    private var hybridSearchBanner: some View {
        let decomp = hybridDecomposition
        let isHybridOn = appState.isSemanticInputActive

        return HStack(spacing: 8) {
            Image(systemName: isHybridOn ? "sparkles" : "line.3.horizontal.decrease.circle")
                .font(.caption.weight(.semibold))
                .foregroundStyle(isHybridOn ? Color.accentColor : Color.secondary)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(
                        isHybridOn
                            ? TroveL10n.t("dsl.v100.hybrid.active_title", fallback: "混合语义检索已联动")
                            : TroveL10n.t("dsl.v100.hybrid.symbolic_title", fallback: "符号精确检索（可混排语义词）")
                    )
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.primary)

                    if !decomp.structured.isEmpty {
                        Text(TroveL10n.f("dsl.v100.hybrid.rule_count", fallback: "%lld 条精确约束", decomp.structured.count))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(Color.accentColor)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.accentColor.opacity(0.12), in: Capsule())
                    }
                }

                if !decomp.freeText.isEmpty {
                    Text(
                        isHybridOn
                            ? TroveL10n.f("dsl.v100.hybrid.sem_phrase", fallback: "语义短语：「%@」与精确约束并行生效", decomp.freeText)
                            : TroveL10n.f("dsl.v100.hybrid.lex_phrase", fallback: "关键词：「%@」", decomp.freeText)
                    )
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                } else {
                    Text(TroveL10n.t(
                        "dsl.v100.hybrid.hint",
                        fallback: "可直接混输自然语言与 DSL 语法（如：暖阳肖像 #人像 aesthetic>=0.8）"
                    ))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                }
            }

            Spacer(minLength: 4)

            if canUseSemanticFusion {
                Button {
                    toggleUnifiedHybridMode()
                } label: {
                    Label(
                        isHybridOn
                            ? TroveL10n.t("dsl.v100.hybrid.mode_on", fallback: "混合语义")
                            : TroveL10n.t("dsl.v100.hybrid.mode_off", fallback: "切换语义"),
                        systemImage: isHybridOn ? "sparkles" : "sparkle"
                    )
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(isHybridOn ? Color.accentColor : Color.primary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        isHybridOn ? Color.accentColor.opacity(0.15) : TroveGlassTokens.recessedWellFill,
                        in: Capsule()
                    )
                }
                .buttonStyle(.plain)
                .help(TroveL10n.t(
                    "dsl.v100.hybrid.toggle_help",
                    fallback: "在保留所有结构化 DSL 约束的同时，开启或关闭语义向量融合排序"
                ))
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(TroveGlassTokens.recessedWellFill.opacity(0.65), in: RoundedRectangle(cornerRadius: TroveGlassTokens.controlRadius, style: .continuous))
    }

    private func toggleUnifiedHybridMode() {
        let currentQuery = appState.searchText
        if appState.searchMode == .semantic {
            appState.searchMode = .keyword
            if currentQuery.trimmingCharacters(in: .whitespaces).hasPrefix("~") {
                appState.searchText = String(currentQuery.trimmingCharacters(in: .whitespaces).dropFirst())
                    .trimmingCharacters(in: .whitespaces)
            }
            appState.activeWhitelistIds = nil
            appState.activeSimilarityBanner = nil
            appState.runQueryAndLayout()
        } else {
            appState.searchMode = .semantic
            if appState.scope == .people || appState.scope == .moodboards {
                appState.setScope(.all)
            }
            triggerUnifiedQuery()
        }
    }

    private func triggerUnifiedQuery() {
        let decomp = Self.decomposeHybridQuery(appState.searchText)
        if appState.isSemanticInputActive && (!decomp.freeText.isEmpty || appState.semanticReferenceItemIdx != nil) {
            appState.runSemanticSearch()
        } else {
            appState.runQueryAndLayoutAsync()
        }
    }

    private func applyCompletion(_ token: String) {
        appState.searchText = AppState.applyingDSLToken(token, to: appState.searchText, replacingTrailingPartial: true)
        triggerUnifiedQuery()
    }

    private func insertSnippet(_ token: String) {
        let shouldReplace = !trailingFragment.isEmpty && token.lowercased().hasPrefix(trailingFragment.lowercased())
        appState.searchText = AppState.applyingDSLToken(token, to: appState.searchText, replacingTrailingPartial: shouldReplace)
        if !token.hasSuffix(":") && token != "#" && token != "@" {
            triggerUnifiedQuery()
        }
    }
}

// MARK: - Interactive Hybrid Capsule DSL Token Strip

struct SearchDSLCapsuleStripView: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var searchDSL: SearchDSLStore
    @ObservedObject private var aiModels: AIModelManager
    @ObservedObject private var semanticEngine: SemanticSearchEngine
    let maxWidth: CGFloat

    init(appState: AppState, maxWidth: CGFloat) {
        self.appState = appState
        self._searchDSL = ObservedObject(wrappedValue: appState.searchDSL)
        self._aiModels = ObservedObject(wrappedValue: appState.aiModels)
        self._semanticEngine = ObservedObject(wrappedValue: appState.semanticEngine)
        self.maxWidth = maxWidth
    }

    private var hasLeadingTilde: Bool {
        appState.searchText.trimmingCharacters(in: .whitespaces).hasPrefix("~")
    }

    private var normalizedSearchBody: String {
        let trimmed = appState.searchText.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("~") {
            return String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces)
        }
        return appState.searchText
    }

    private var activeDSLTokens: [AppState.SearchDSLChipToken] {
        // Unified Hybrid Search: never suppress structured DSL capsules when semantic search is active.
        AppState.parseSearchDSLTokens(normalizedSearchBody)
            .filter(\.isStructuredOrNegated)
    }

    private var freeSemanticPhrase: String {
        DSLAssistPopoverView.decomposeHybridQuery(appState.searchText).freeText
    }

    private var canUseSemanticFusion: Bool {
        appState.aiModels.isSemanticReady && appState.semanticEngine.indexedCount >= 2
    }

    var body: some View {
        let tokens = activeDSLTokens
        let phrase = freeSemanticPhrase
        let showSemanticChip = appState.isSemanticInputActive && !phrase.isEmpty

        if !tokens.isEmpty || showSemanticChip {
            HStack(spacing: 6) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        if showSemanticChip {
                            semanticHybridChip(phrase: phrase)
                        }

                        ForEach(tokens) { tok in
                            SearchDSLTokenCapsulePill(
                                token: tok,
                                onToggleNegation: {
                                    let updatedBody = AppState.togglingSearchToken(at: tok.index, in: normalizedSearchBody)
                                    appState.searchText = hasLeadingTilde ? "~\(updatedBody)" : updatedBody
                                    reExecuteUnifiedSearch()
                                },
                                onRemove: {
                                    let updatedBody = AppState.removingSearchToken(at: tok.index, in: normalizedSearchBody)
                                    appState.searchText = hasLeadingTilde && !updatedBody.isEmpty ? "~\(updatedBody)" : updatedBody
                                    reExecuteUnifiedSearch()
                                }
                            )
                            .equatable()
                        }
                    }
                    .padding(.vertical, 2)
                }
                .frame(minWidth: 0, maxWidth: .infinity)

                if canUseSemanticFusion && !tokens.isEmpty {
                    hybridFusionTogglePill
                }

                Button {
                    appState.showDSLAssistPopover.toggle()
                } label: {
                    Label(TroveL10n.t("dsl.v095.syntax_btn", fallback: "语法"), systemImage: "plus.circle")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(TroveGlassTokens.recessedWellFill, in: Capsule())
                }
                .buttonStyle(.plain)
                .fixedSize()
                .help(TroveL10n.t("dsl.v095.syntax_btn_help", fallback: "展开或收起搜索语法引导卡"))
                .accessibilityLabel(TroveL10n.t("dsl.v095.syntax_btn_help", fallback: "展开或收起搜索语法引导卡"))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .frame(maxWidth: max(240.0, maxWidth), alignment: .leading)
            .troveGlassCapsule(interactive: false)
        }
    }

    private func semanticHybridChip(phrase: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: "sparkles")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(Color.purple)
            Text(TroveL10n.f("dsl.v100.chip.semantic", fallback: "语义: %@", phrase))
                .font(.caption.weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
            Button {
                // Switch back to pure symbolic DSL without deleting structured tokens
                appState.searchMode = .keyword
                if hasLeadingTilde {
                    appState.searchText = normalizedSearchBody
                }
                appState.activeWhitelistIds = nil
                appState.activeSimilarityBanner = nil
                appState.runQueryAndLayout()
                appState.recordNavigationStateSnapshot(captureScrollAnchor: true)
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.secondary)
                    .frame(width: 14, height: 14)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help(TroveL10n.t("dsl.v100.chip.exit_semantic_help", fallback: "切回纯精确词法（保留结构化 DSL 胶囊）"))
            .accessibilityLabel(TroveL10n.t("dsl.v100.chip.exit_semantic_help", fallback: "切回纯精确词法（保留结构化 DSL 胶囊）"))
        }
        .padding(.leading, 8)
        .padding(.trailing, 6)
        .padding(.vertical, 4)
        .background(Color.purple.opacity(0.13), in: Capsule())
        .overlay(
            Capsule()
                .strokeBorder(Color.purple.opacity(0.28), lineWidth: 0.6)
                .allowsHitTesting(false)
        )
    }

    private var hybridFusionTogglePill: some View {
        let isHybridOn = appState.isSemanticInputActive
        return Button {
            if isHybridOn {
                appState.searchMode = .keyword
                if hasLeadingTilde {
                    appState.searchText = normalizedSearchBody
                }
                appState.activeWhitelistIds = nil
                appState.activeSimilarityBanner = nil
                appState.runQueryAndLayout()
            } else {
                appState.searchMode = .semantic
                if appState.scope == .people || appState.scope == .moodboards {
                    appState.setScope(.all)
                }
                reExecuteUnifiedSearch()
            }
        } label: {
            Label(
                isHybridOn
                    ? TroveL10n.t("dsl.v100.hybrid.pill_on", fallback: "语义融合")
                    : TroveL10n.t("dsl.v100.hybrid.pill_off", fallback: "叠加语义"),
                systemImage: isHybridOn ? "sparkles" : "sparkle"
            )
            .font(.caption2.weight(.semibold))
            .foregroundStyle(isHybridOn ? Color.purple : Color.secondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                isHybridOn ? Color.purple.opacity(0.14) : TroveGlassTokens.recessedWellFill,
                in: Capsule()
            )
        }
        .buttonStyle(.plain)
        .fixedSize()
        .help(TroveL10n.t("dsl.v100.hybrid.toggle_help", fallback: "在保留所有结构化 DSL 约束的同时，开启或关闭语义向量融合排序"))
        .accessibilityLabel(TroveL10n.t("dsl.v100.hybrid.toggle_help", fallback: "在保留所有结构化 DSL 约束的同时，开启或关闭语义向量融合排序"))
    }

    private func reExecuteUnifiedSearch() {
        let decomp = DSLAssistPopoverView.decomposeHybridQuery(appState.searchText)
        if appState.isSemanticInputActive && (!decomp.freeText.isEmpty || appState.semanticReferenceItemIdx != nil) {
            appState.runSemanticSearch()
        } else {
            if appState.isSemanticInputActive && decomp.freeText.isEmpty && appState.semanticReferenceItemIdx == nil {
                appState.activeWhitelistIds = nil
                appState.activeSimilarityBanner = nil
            }
            appState.runQueryAndLayout()
        }
        appState.recordNavigationStateSnapshot(captureScrollAnchor: true)
    }
}

private struct SearchDSLTokenCapsulePill: View, Equatable {
    let token: AppState.SearchDSLChipToken
    let onToggleNegation: () -> Void
    let onRemove: () -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.token == rhs.token
    }

    var body: some View {
        let tint: Color = token.isNegated ? .red : .accentColor
        HStack(spacing: 4) {
            Button(action: onToggleNegation) {
                HStack(spacing: 4) {
                    Image(systemName: token.isNegated ? "minus.circle.fill" : iconForField(token.field))
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(tint)
                    Text(token.displayLabel)
                        .font(.caption.weight(.medium).monospaced())
                        .foregroundStyle(token.isNegated ? Color.red : Color.primary)
                        .lineLimit(1)
                }
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .help(TroveL10n.t("dsl.v095.chip.toggle_tip", fallback: "点按切换包含或排除（-）"))
            .accessibilityLabel(TroveL10n.f("dsl.v095.chip.toggle_a11y", fallback: "切换搜索条件 %@ 的包含或排除", token.displayLabel))

            Button(action: onRemove) {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.secondary)
                    .frame(width: 14, height: 14)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help(TroveL10n.t("dsl.v095.chip.remove_tip", fallback: "移除此搜索条件"))
            .accessibilityLabel(TroveL10n.f("dsl.v095.chip.remove_a11y", fallback: "移除搜索条件 %@", token.displayLabel))
        }
        .padding(.leading, 8)
        .padding(.trailing, 6)
        .padding(.vertical, 4)
        .background(tint.opacity(token.isNegated ? 0.13 : 0.11), in: Capsule())
        .overlay(
            Capsule()
                .strokeBorder(tint.opacity(token.isNegated ? 0.30 : 0.22), lineWidth: 0.6)
                .allowsHitTesting(false)
        )
    }

    private func iconForField(_ field: String) -> String {
        switch field {
        case "#", "tag": return "number"
        case "@", "person": return "person"
        case "folder": return "folder.fill"
        case "aesthetic", "sharp", "blur", "is": return "sparkles"
        case "vlm", "style", "lighting", "mood": return "text.bubble"
        case "c2pa": return "checkmark.seal.fill"
        case "link", "has": return "link"
        case "revs", "rev", "revisions": return "clock.arrow.circlepath"
        case "cam", "camera", "lens": return "camera"
        case "bpm", "key", "lufs": return "waveform"
        case "btime", "mtime", "taken", "date": return "calendar"
        default: return "line.3.horizontal.decrease.circle"
        }
    }
}
