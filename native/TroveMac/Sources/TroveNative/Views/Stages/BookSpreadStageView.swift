import AppKit
import Foundation
import ImageIO
import PDFKit
import Quartz
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Phase 4 D7 Book / Artbook / EPUB / Office Spread Stage View

struct BookSpreadStageView: View {
    let appState: AppState
    let context: AssetStageContext
    let primaryURL: URL
    var initialPage: Int? = nil
    var onConsumeArrowKeys: Bool = false
    var onToast: ((String, ToastSeverity) -> Void)? = nil

    private enum BookKind {
        case pdf
        case cbz
        case epub
        case unsupportedRAR
        case officeQuickLook
        case rtf
        case csv
    }

    private struct ChapterItem: Identifiable, Hashable {
        let id: String
        let title: String
        let pageIndex: Int // 0-based
    }

    private static let officeExts: Set<String> = [
        "doc", "docx", "xls", "xlsx", "ppt", "pptx", "key", "numbers", "pages",
    ]

    @Environment(\.colorScheme) private var colorScheme

    @ViewState private var resolvedKind: BookKind = .pdf
    @ViewState private var isSpreadMode: Bool = true
    @ViewState private var isRTL: Bool = false
    @ViewState private var coverSolo: Bool = true
    @ViewState private var zoomScale: Double = 1.0
    @ViewState private var zoomGestureBase: Double = 1.0
    @ViewState private var epubTheme: EPUBReadingTheme = .light
    @ViewState private var hasInitializedEpubTheme: Bool = false

    @ViewState private var currentPageIndex: Int = 0 // 0-based primary page
    @ViewState private var totalPages: Int = 0
    @ViewState private var chapters: [ChapterItem] = []
    @ViewState private var showChaptersPopover: Bool = false

    // Search state (async off-MainActor)
    @ViewState private var searchQuery: String = ""
    @ViewState private var searchMatchPages: [Int] = []
    @ViewState private var pdfSearchSelections: [PDFSelection] = []
    @ViewState private var searchHitCursor: Int = 0
    @ViewState private var pdfSearchToken: UInt64 = 0
    @ViewState private var pdfNavigationToken: UInt64 = 0
    @ViewState private var isSearching: Bool = false
    @ViewState private var searchTask: Task<Void, Never>? = nil
    @FocusState private var isSearchFocused: Bool

    // Locked PDF password state
    @ViewState private var isPDFLocked: Bool = false
    @ViewState private var pdfPasswordInput: String = ""
    @ViewState private var pdfUnlockError: String? = nil

    // EPUB DRM / rich backend
    @ViewState private var epubDRMReason: String? = nil
    @ViewState private var epubAuthor: String? = nil
    @ViewState private var epubChapters: [EPUBChapterSpec] = []

    // Office / RTF / CSV / RAR diagnostics
    @ViewState private var rtfAttributed: NSAttributedString? = nil
    @ViewState private var csvRows: [[String]] = []
    @ViewState private var csvTruncated: Bool = false
    @ViewState private var loadErrorMessage: String? = nil

    // Loaded backends
    @ViewState private var pdfDoc: PDFDocument? = nil
    @ViewState private var zipReader: ZipArchiveReader? = nil
    @ViewState private var cbzImageEntries: [ZipCentralEntry] = []
    @ViewState private var renderedLeftImage: CGImage? = nil
    @ViewState private var renderedRightImage: CGImage? = nil
    @ViewState private var isLoading: Bool = true
    @ViewState private var isExcerpting: Bool = false
    @ViewState private var loadTask: Task<Void, Never>? = nil
    @ViewState private var renderTask: Task<Void, Never>? = nil

    private var isDark: Bool { colorScheme == .dark }

    private var cardBackground: Color {
        isDark ? Color(white: 0.11).opacity(0.96) : Color(nsColor: .windowBackgroundColor).opacity(0.98)
    }

    private var stageBackground: Color {
        isDark ? Color.black.opacity(0.36) : Color(nsColor: .controlBackgroundColor)
    }

    private var chipFill: Color {
        isDark ? Color.white.opacity(0.11) : Color.black.opacity(0.065)
    }

    private var borderColor: Color {
        isDark ? Color.white.opacity(0.14) : Color.black.opacity(0.12)
    }

    private var bookTitle: String {
        context.name.isEmpty ? primaryURL.deletingPathExtension().lastPathComponent : context.name
    }

    private var isPagedVisualBook: Bool {
        resolvedKind == .pdf || resolvedKind == .cbz || resolvedKind == .epub
    }

    /// Computes the `(primary, secondary)` 0-based page indices for the current spread,
    /// honoring `isSpreadMode` and `coverSolo` (cover page 0 solo, then 1–2, 3–4, ...).
    private func spreadIndices(for primaryIdx: Int) -> (first: Int, second: Int?) {
        guard totalPages > 0 else { return (0, nil) }
        let clamped = max(0, min(totalPages - 1, primaryIdx))
        guard isSpreadMode && resolvedKind != .epub else {
            return (clamped, nil)
        }
        if coverSolo && clamped == 0 {
            return (0, nil)
        }
        let next = clamped + 1
        return (clamped, next < totalPages ? next : nil)
    }

    private func normalizedSpreadAnchor(_ rawIdx: Int) -> Int {
        guard totalPages > 0 else { return 0 }
        let clamped = max(0, min(totalPages - 1, rawIdx))
        guard isSpreadMode && resolvedKind != .epub else { return clamped }
        if coverSolo {
            if clamped == 0 { return 0 }
            // Align to odd indices (1, 3, 5, ...)
            return (clamped % 2 == 1) ? clamped : max(1, clamped - 1)
        } else {
            // Align to even indices (0, 2, 4, ...)
            return clamped - (clamped % 2)
        }
    }

    private var canStepBackward: Bool {
        currentPageIndex > 0
    }

    private var canStepForward: Bool {
        guard totalPages > 0 else { return false }
        let pair = spreadIndices(for: currentPageIndex)
        let lastVisible = pair.second ?? pair.first
        return lastVisible + 1 < totalPages
    }

    private var searchHitCount: Int {
        resolvedKind == .pdf ? pdfSearchSelections.count : searchMatchPages.count
    }

    var body: some View {
        VStack(spacing: 10) {
            topToolbar

            // Main Reading Stage
            ZStack {
                if isLoading {
                    ProgressView(TroveL10n.t("book.loading", fallback: "正在加载画册 / 电子书…"))
                        .controlSize(.large)
                } else if isPDFLocked {
                    lockedPDFPrompt
                } else if let drmMsg = epubDRMReason {
                    honestUnsupportedCard(
                        icon: "lock.doc.fill",
                        tint: .orange,
                        title: TroveL10n.t("book.epub.drm_title", fallback: "受 DRM 保护的电子书"),
                        detail: drmMsg
                    )
                } else if resolvedKind == .unsupportedRAR {
                    honestUnsupportedCard(
                        icon: "archivebox.fill",
                        tint: .orange,
                        title: TroveL10n.t("book.cbr.unsupported_title", fallback: "暂不支持 RAR 压缩漫画 (.cbr)"),
                        detail: TroveL10n.t(
                            "book.cbr.unsupported_detail",
                            fallback: "此 .cbr 文件使用专有 RAR 压缩格式，内置画册阅读器支持 ZIP / CBZ。可使用快速查看或外部漫画阅读器打开，或转换为 .cbz。"
                        )
                    )
                } else if resolvedKind == .officeQuickLook {
                    TroveEmbeddedQuickLookView(url: primaryURL)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                } else if resolvedKind == .rtf {
                    if let attr = rtfAttributed {
                        RichRTFDocumentView(attributedString: attr, zoomScale: zoomScale)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    } else {
                        emptyErrorBody
                    }
                } else if resolvedKind == .csv {
                    csvTableBody
                } else if totalPages == 0 {
                    emptyErrorBody
                } else if resolvedKind == .epub {
                    epubReaderBody
                } else if resolvedKind == .pdf, let doc = pdfDoc {
                    NativeSpreadPDFView(
                        document: doc,
                        isSpreadMode: isSpreadMode,
                        coverSolo: coverSolo,
                        isRTL: isRTL,
                        zoomScale: zoomScale,
                        isDark: isDark,
                        targetPageIndex: currentPageIndex,
                        navigationToken: pdfNavigationToken,
                        highlightedSelections: pdfSearchSelections,
                        activeSelectionIndex: pdfSearchSelections.indices.contains(searchHitCursor) ? searchHitCursor : -1,
                        searchToken: pdfSearchToken,
                        onPageChanged: { newPage in
                            let anchor = normalizedSpreadAnchor(newPage)
                            if anchor != currentPageIndex {
                                currentPageIndex = anchor
                                persistReadingProgress()
                            }
                        }
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                } else {
                    imageSpreadBody
                }
            }
            .frame(maxWidth: .infinity, minHeight: 360, maxHeight: 560)
            .background(stageBackground, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(borderColor, lineWidth: 0.75)
            )

            if isPagedVisualBook && !isPDFLocked && epubDRMReason == nil && totalPages > 0 {
                bottomNavigationBar
            }
        }
        .padding(18)
        .frame(maxWidth: 1120, maxHeight: 720)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(cardBackground)
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(borderColor, lineWidth: 1)
                )
        )
        .shadow(color: .black.opacity(isDark ? 0.45 : 0.18), radius: 28, y: 12)
        .onAppear {
            if !hasInitializedEpubTheme {
                epubTheme = (colorScheme == .dark) ? .dark : .light
                hasInitializedEpubTheme = true
            }
            loadDocument()
        }
        .troveOnChange(of: primaryURL) { _, _ in loadDocument() }
        .onReceive(NotificationCenter.default.publisher(for: .troveJumpToBookPage)) { note in
            guard let targetId = note.userInfo?["itemId"] as? String,
                  targetId == context.itemId,
                  let pageNum = note.userInfo?["page"] as? Int
            else { return }
            jumpToPage(max(0, min(max(0, totalPages - 1), pageNum - 1)))
        }
        .onReceive(NotificationCenter.default.publisher(for: .troveBookTurnPage)) { note in
            guard isPagedVisualBook, totalPages > 0 else { return }
            if let targetId = note.userInfo?["itemId"] as? String, targetId != context.itemId {
                return
            }
            if let box = note.object as? LightboxEscapeConsumeBox {
                box.consumed = true
            }
            if let delta = note.userInfo?["delta"] as? Int {
                // Honor RTL manga reading direction: Left arrow (-1) advances forward, Right arrow (+1) goes backward.
                stepPage(forward: isRTL ? (delta < 0) : (delta > 0))
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .troveLightboxEscapePressed)) { note in
            if showChaptersPopover {
                showChaptersPopover = false
                (note.object as? LightboxEscapeConsumeBox)?.consumed = true
            } else if !searchQuery.isEmpty || isSearching || !searchMatchPages.isEmpty || !pdfSearchSelections.isEmpty {
                clearSearch()
                (note.object as? LightboxEscapeConsumeBox)?.consumed = true
            }
        }
        .troveOnKeyPress(characters: CharacterSet(charactersIn: "fF")) { press in
            if press.modifiers.contains(.command) && (isPagedVisualBook || resolvedKind == .csv) {
                isSearchFocused = true
                return .handled
            }
            return .ignored
        }
        .troveOnKeyPress(.leftArrow) {
            guard onConsumeArrowKeys && isPagedVisualBook && totalPages > 0 else { return .ignored }
            stepPage(forward: isRTL)
            return .handled
        }
        .troveOnKeyPress(.rightArrow) {
            guard onConsumeArrowKeys && isPagedVisualBook && totalPages > 0 else { return .ignored }
            stepPage(forward: !isRTL)
            return .handled
        }
        .onDisappear {
            persistReadingProgress()
            loadTask?.cancel()
            renderTask?.cancel()
            searchTask?.cancel()
        }
    }

    private func clearSearch() {
        searchTask?.cancel()
        searchQuery = ""
        searchMatchPages = []
        pdfSearchSelections = []
        searchHitCursor = 0
        pdfSearchToken &+= 1
        isSearching = false
    }

    // MARK: - Top Toolbar

    private var topToolbar: some View {
        HStack(spacing: 7) {
            Image(systemName: toolbarIcon)
                .font(.callout.weight(.semibold))
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 1) {
                Text(bookTitle)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                if let author = epubAuthor, !author.isEmpty {
                    Text(author)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            if !chapters.isEmpty {
                Button {
                    showChaptersPopover.toggle()
                } label: {
                    Label(TroveL10n.f("book.toc_count", fallback: "目录 (%d)", chapters.count), systemImage: "list.bullet.indent")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(chipFill, in: Capsule())
                }
                .buttonStyle(.plain)
                .popover(isPresented: $showChaptersPopover, arrowEdge: .bottom) {
                    chaptersPopover
                }
            }

            if isPagedVisualBook || resolvedKind == .csv {
                HStack(spacing: 5) {
                    if isSearching {
                        ProgressView().controlSize(.mini).tint(.cyan)
                    } else {
                        Image(systemName: "magnifyingglass")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    TextField(TroveL10n.t("book.search_placeholder", fallback: "页内搜索关键词… (⌘F)"), text: $searchQuery)
                        .textFieldStyle(.plain)
                        .font(.caption)
                        .foregroundStyle(.primary)
                        .focused($isSearchFocused)
                        .frame(width: 124)
                        .onSubmit { runKeywordSearch() }
                        .troveOnKeyPress(.escape) {
                            if !searchQuery.isEmpty || isSearching || searchHitCount > 0 {
                                clearSearch()
                                return .handled
                            }
                            return .ignored
                        }
                    if searchHitCount > 0 {
                        Text("\(searchHitCursor + 1)/\(searchHitCount)")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.cyan)
                        Button { stepSearchHit(-1) } label: {
                            Image(systemName: "chevron.up")
                                .font(.system(size: 9, weight: .bold))
                                .frame(minWidth: 24, minHeight: 24)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(TroveL10n.t("code.find_prev", fallback: "上一处匹配"))
                        .accessibilityLabel(TroveL10n.t("code.find_prev", fallback: "上一处匹配"))
                        Button { stepSearchHit(1) } label: {
                            Image(systemName: "chevron.down")
                                .font(.system(size: 9, weight: .bold))
                                .frame(minWidth: 24, minHeight: 24)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(TroveL10n.t("code.find_next", fallback: "下一处匹配"))
                        .accessibilityLabel(TroveL10n.t("code.find_next", fallback: "下一处匹配"))
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(stageBackground, in: Capsule())
                .overlay(Capsule().strokeBorder(borderColor, lineWidth: 0.6))
            }

            Spacer(minLength: 6)

            // EPUB Light / Sepia / Dark Reading Theme Picker
            if resolvedKind == .epub {
                Picker("", selection: $epubTheme) {
                    ForEach(EPUBReadingTheme.allCases, id: \.self) { t in
                        Text(t.displayName).tag(t)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 138)
                .help(TroveL10n.t("book.epub.theme_help", fallback: "切换电子书阅读主题（亮色 / 护眼 / 深色）"))
            }

            // Zoom controls (PDF / CBZ / EPUB / RTF)
            if isPagedVisualBook || resolvedKind == .rtf {
                HStack(spacing: 4) {
                    Button {
                        zoomScale = max(0.75, (zoomScale - 0.25).rounded(toPlaces: 2))
                        zoomGestureBase = zoomScale
                    } label: {
                        Image(systemName: "minus.magnifyingglass")
                            .font(.caption2)
                            .frame(minWidth: 24, minHeight: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(TroveL10n.t("common.zoom_out", fallback: "缩小"))
                    .accessibilityLabel(TroveL10n.t("common.zoom_out", fallback: "缩小"))
                    .disabled(zoomScale <= 0.76)

                    Button {
                        zoomScale = 1.0
                        zoomGestureBase = 1.0
                    } label: {
                        Text("\(Int((zoomScale * 100).rounded()))%")
                            .font(.caption2.monospacedDigit())
                            .frame(minWidth: 36, minHeight: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(TroveL10n.t("book.zoom_reset", fallback: "重置缩放至 100%"))

                    Button {
                        zoomScale = min(3.0, (zoomScale + 0.25).rounded(toPlaces: 2))
                        zoomGestureBase = zoomScale
                    } label: {
                        Image(systemName: "plus.magnifyingglass")
                            .font(.caption2)
                            .frame(minWidth: 24, minHeight: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(TroveL10n.t("common.zoom_in", fallback: "放大"))
                    .accessibilityLabel(TroveL10n.t("common.zoom_in", fallback: "放大"))
                    .disabled(zoomScale >= 2.99)
                }
                .foregroundStyle(.primary.opacity(0.88))
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(chipFill, in: Capsule())
            }

            if isPagedVisualBook {
                // RTL Manga toggle
                Button {
                    isRTL.toggle()
                    persistReadingProgress()
                } label: {
                    Label(
                        isRTL ? TroveL10n.t("book.rtl", fallback: "右→左") : TroveL10n.t("book.ltr", fallback: "左→右"),
                        systemImage: isRTL ? "arrow.left.to.line" : "arrow.right.to.line"
                    )
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(isRTL ? .white : .primary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4.5)
                    .background(isRTL ? Color.purple.opacity(0.75) : chipFill, in: Capsule())
                }
                .buttonStyle(.plain)
                .help(TroveL10n.t("book.rtl_help", fallback: "切换日漫 / 阿拉伯语从右到左阅读方向"))

                if resolvedKind != .epub && isSpreadMode {
                    Button {
                        coverSolo.toggle()
                        currentPageIndex = normalizedSpreadAnchor(currentPageIndex)
                        pdfNavigationToken &+= 1
                        renderCurrentSpread()
                        persistReadingProgress()
                    } label: {
                        Text(TroveL10n.t("book.cover_solo", fallback: "封面单页"))
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(coverSolo ? .white : .primary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4.5)
                            .background(coverSolo ? Color.teal.opacity(0.75) : chipFill, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .help(TroveL10n.t("book.cover_solo_help", fallback: "双页跨页时第 1 页作为独立封面显示"))
                }

                // 1-Up / 2-Up Spread Toggle
                Button {
                    isSpreadMode.toggle()
                    currentPageIndex = normalizedSpreadAnchor(currentPageIndex)
                    pdfNavigationToken &+= 1
                    renderCurrentSpread()
                    persistReadingProgress()
                } label: {
                    Label(
                        isSpreadMode
                            ? TroveL10n.t("book.spread_two_up", fallback: "双页跨页")
                            : TroveL10n.t("book.spread_one_up", fallback: "单页视图"),
                        systemImage: isSpreadMode ? "book.fill" : "doc.fill"
                    )
                    .font(.caption.weight(.medium))
                    .foregroundStyle(isSpreadMode ? .white : .primary)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4.5)
                    .background(isSpreadMode ? Color.accentColor.opacity(0.85) : chipFill, in: Capsule())
                }
                .buttonStyle(.plain)

                // Moodboard Excerpt (supports both left & right page in 2-up spread!)
                let pair = spreadIndices(for: currentPageIndex)
                if let secondIdx = pair.second {
                    Menu {
                        Button(TroveL10n.f("book.excerpt_page_n", fallback: "摘录第 %d 页到情绪板", pair.first + 1)) {
                            excerptPageToMoodboard(pageIdx: pair.first)
                        }
                        Button(TroveL10n.f("book.excerpt_page_n", fallback: "摘录第 %d 页到情绪板", secondIdx + 1)) {
                            excerptPageToMoodboard(pageIdx: secondIdx)
                        }
                    } label: {
                        excerptButtonLabel
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .disabled(totalPages == 0 || isExcerpting)
                } else {
                    Button {
                        excerptPageToMoodboard(pageIdx: pair.first)
                    } label: {
                        excerptButtonLabel
                    }
                    .buttonStyle(.plain)
                    .disabled(totalPages == 0 || isExcerpting)
                    .help(TroveL10n.t("book.excerpt_help", fallback: "将当前页渲染为 Display P3 图片加入情绪板，并建立 book_excerpt 双向回跳链接"))
                }
            } else {
                Button {
                    NSWorkspace.shared.open(primaryURL)
                } label: {
                    Label(TroveL10n.t("common.open_default_app", fallback: "默认应用打开"), systemImage: "arrow.up.forward.app")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4.5)
                        .background(Color.accentColor.opacity(0.85), in: Capsule())
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var toolbarIcon: String {
        switch resolvedKind {
        case .pdf, .cbz, .epub: return "book.pages.fill"
        case .unsupportedRAR: return "archivebox.fill"
        case .officeQuickLook, .rtf: return "doc.richtext.fill"
        case .csv: return "tablecells.fill"
        }
    }

    private var excerptButtonLabel: some View {
        HStack(spacing: 5) {
            if isExcerpting {
                ProgressView().controlSize(.mini).tint(.white)
            } else {
                Image(systemName: "rectangle.badge.plus")
                    .font(.caption.weight(.semibold))
            }
            Text(TroveL10n.t("book.excerpt_moodboard", fallback: "摘录到情绪板"))
                .font(.caption.weight(.semibold))
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 11)
        .padding(.vertical, 5)
        .background(Color.orange.opacity(0.88), in: Capsule())
    }

    private var chaptersPopover: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(chapters) { ch in
                    Button {
                        showChaptersPopover = false
                        jumpToPage(ch.pageIndex)
                    } label: {
                        HStack {
                            Text(ch.title)
                                .font(.caption)
                                .lineLimit(1)
                            Spacer()
                            Text("P.\(ch.pageIndex + 1)")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(8)
        }
        .frame(width: 280)
        .frame(maxHeight: 340)
    }

    // MARK: - Spread / Special Format Bodies

    private var imageSpreadBody: some View {
        let pair = spreadIndices(for: currentPageIndex)
        let visualFirst: CGImage? = isRTL ? renderedRightImage : renderedLeftImage
        let visualSecond: CGImage? = isRTL ? renderedLeftImage : renderedRightImage
        let showDual = isSpreadMode && pair.second != nil

        return GeometryReader { geo in
            ScrollView([.horizontal, .vertical], showsIndicators: zoomScale > 1.02) {
                HStack(spacing: showDual ? 6 : 0) {
                    if showDual {
                        if let img1 = visualFirst {
                            pageImageView(img1)
                        }
                        if let img2 = visualSecond {
                            pageImageView(img2)
                        }
                    } else if let solo = renderedLeftImage {
                        pageImageView(solo)
                    }
                }
                .padding(12)
                .frame(
                    width: max(geo.size.width, geo.size.width * zoomScale),
                    height: max(geo.size.height, geo.size.height * zoomScale)
                )
            }
            .troveMagnifyGesture(
                onChanged: { magnification in
                    zoomScale = min(3.0, max(0.75, zoomGestureBase * magnification))
                },
                onEnded: { _ in
                    zoomGestureBase = zoomScale
                }
            )
        }
    }

    @ViewBuilder
    private func pageImageView(_ cg: CGImage) -> some View {
        Image(nsImage: NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height)))
            .resizable()
            .aspectRatio(contentMode: .fit)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private var epubReaderBody: some View {
        if let reader = zipReader, epubChapters.indices.contains(currentPageIndex) {
            let ch = epubChapters[currentPageIndex]
            SandboxedEPUBWebView(
                reader: reader,
                chapterZipPath: ch.zipPath,
                isSpreadMode: isSpreadMode,
                isRTL: isRTL,
                zoomScale: zoomScale,
                theme: epubTheme,
                onNavigateToZipPath: { targetPath in
                    if let hitIdx = epubChapters.firstIndex(where: { $0.zipPath.caseInsensitiveCompare(targetPath) == .orderedSame }) {
                        jumpToPage(hitIdx)
                    }
                }
            )
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .padding(6)
        } else {
            emptyErrorBody
        }
    }

    private var lockedPDFPrompt: some View {
        VStack(spacing: 12) {
            Image(systemName: "lock.fill")
                .font(.system(size: 32))
                .foregroundStyle(.orange)
            Text(TroveL10n.t("book.pdf.locked_title", fallback: "该 PDF 已设置密码保护"))
                .font(.headline)
                .foregroundStyle(.primary)
            Text(TroveL10n.t("book.pdf.locked_subtitle", fallback: "输入文档密码以在只读画册视图中预览页面与目录"))
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack(spacing: 8) {
                SecureField(TroveL10n.t("book.pdf.password_placeholder", fallback: "输入 PDF 密码…"), text: $pdfPasswordInput)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 220)
                    .onSubmit { attemptUnlockPDF() }
                Button(TroveL10n.t("book.pdf.unlock_btn", fallback: "解锁")) {
                    attemptUnlockPDF()
                }
                .buttonStyle(.borderedProminent)
                .disabled(pdfPasswordInput.isEmpty)
            }
            if let err = pdfUnlockError {
                Text(err)
                    .font(.caption2)
                    .foregroundStyle(.red)
            }
        }
        .padding(24)
    }

    private func honestUnsupportedCard(icon: String, tint: Color, title: String, detail: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 36))
                .foregroundStyle(tint)
            Text(title)
                .font(.headline)
                .foregroundStyle(.primary)
            Text(detail)
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 460)
            HStack(spacing: 10) {
                Button {
                    NSWorkspace.shared.open(primaryURL)
                } label: {
                    Label(TroveL10n.t("common.open_default_app", fallback: "默认应用打开"), systemImage: "arrow.up.forward.app")
                        .font(.caption.weight(.medium))
                }
                .buttonStyle(.borderedProminent)

                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([primaryURL])
                } label: {
                    Label(TroveL10n.t("common.reveal_finder", fallback: "在 Finder 中显示"), systemImage: "folder")
                        .font(.caption.weight(.medium))
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(28)
    }

    private var csvTableBody: some View {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filteredRows: [(Int, [String])] = csvRows.enumerated().filter { idx, row in
            if idx == 0 || q.isEmpty { return true }
            return row.contains(where: { $0.lowercased().contains(q) })
        }
        return VStack(spacing: 0) {
            if csvTruncated {
                HStack(spacing: 6) {
                    Image(systemName: "info.circle").font(.caption2)
                    Text(TroveL10n.t("book.csv.truncated", fallback: "仅预览前 500 行 / 64 列以保持流畅"))
                        .font(.caption2)
                    Spacer()
                }
                .foregroundStyle(.orange)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color.orange.opacity(0.12))
            }
            ScrollView([.horizontal, .vertical]) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(filteredRows, id: \.0) { rowIdx, cells in
                        HStack(spacing: 0) {
                            Text(rowIdx == 0 ? "#" : "\(rowIdx)")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .frame(minWidth: 44, alignment: .trailing)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 5)
                            ForEach(Array(cells.enumerated()), id: \.offset) { _, val in
                                Text(val)
                                    .font(rowIdx == 0 ? .caption.weight(.semibold) : .caption.monospaced())
                                    .foregroundStyle(.primary)
                                    .lineLimit(2)
                                    .frame(width: 140, alignment: .leading)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 5)
                                    .overlay(
                                        Rectangle().frame(width: 0.5).foregroundStyle(borderColor.opacity(0.5)),
                                        alignment: .leading
                                    )
                            }
                        }
                        .background(rowIdx == 0 ? chipFill : (rowIdx % 2 == 0 ? chipFill.opacity(0.35) : Color.clear))
                    }
                }
            }
        }
    }

    private var emptyErrorBody: some View {
        VStack(spacing: 8) {
            Image(systemName: "doc.questionmark")
                .font(.title2)
                .foregroundStyle(.secondary)
            Text(loadErrorMessage ?? TroveL10n.t("book.parse_failed", fallback: "无法解析该文档内容"))
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Bottom Page Scrubber

    private var bottomNavigationBar: some View {
        let pair = spreadIndices(for: currentPageIndex)
        let leftBtnDisabled = isRTL ? !canStepForward : !canStepBackward
        let rightBtnDisabled = isRTL ? !canStepBackward : !canStepForward

        return HStack(spacing: 10) {
            Button {
                stepPage(forward: isRTL)
            } label: {
                Image(systemName: "chevron.left")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.primary)
                    .frame(width: 28, height: 26)
                    .background(chipFill, in: Circle())
            }
            .buttonStyle(.plain)
            .help(TroveL10n.t("book.prev_page", fallback: "上一页"))
            .accessibilityLabel(TroveL10n.t("book.prev_page", fallback: "上一页"))
            .disabled(leftBtnDisabled)

            if totalPages > 1 {
                Slider(
                    value: Binding(
                        get: { Double(currentPageIndex) },
                        set: { next in jumpToPage(Int(next.rounded())) }
                    ),
                    in: 0...Double(max(1, totalPages - 1)),
                    step: 1
                )
                .controlSize(.small)
            }

            let labelText: String = {
                if resolvedKind == .epub {
                    return "Ch.\(currentPageIndex + 1) / \(totalPages)"
                }
                if let second = pair.second {
                    return "\(pair.first + 1)–\(second + 1) / \(totalPages)"
                }
                return "\(pair.first + 1) / \(totalPages)"
            }()
            Text(labelText)
                .font(.caption.monospacedDigit().weight(.semibold))
                .foregroundStyle(.primary)
                .frame(minWidth: 82, alignment: .center)

            Button {
                stepPage(forward: !isRTL)
            } label: {
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.primary)
                    .frame(width: 28, height: 26)
                    .background(chipFill, in: Circle())
            }
            .buttonStyle(.plain)
            .help(TroveL10n.t("book.next_page", fallback: "下一页"))
            .accessibilityLabel(TroveL10n.t("book.next_page", fallback: "下一页"))
            .disabled(rightBtnDisabled)
        }
    }

    // MARK: - Document Loading, Navigation, Rendering & Async Search

    private func detectBookKind(ext: String, url: URL) -> BookKind {
        switch ext {
        case "cbz":
            return .cbz
        case "cbr":
            // If renamed ZIP with .cbr extension, open transparently as CBZ; otherwise honest RAR notice
            return ZipEmbeddedDecoder.hasZipMagic(url: url) ? .cbz : .unsupportedRAR
        case "epub":
            return .epub
        case "rtf":
            return .rtf
        case "csv", "tsv":
            return .csv
        case let e where Self.officeExts.contains(e):
            return .officeQuickLook
        default:
            return .pdf
        }
    }

    private func loadDocument() {
        loadTask?.cancel()
        renderTask?.cancel()
        searchTask?.cancel()
        isLoading = true
        isPDFLocked = false
        pdfPasswordInput = ""
        pdfUnlockError = nil
        epubDRMReason = nil
        epubAuthor = nil
        rtfAttributed = nil
        csvRows = []
        csvTruncated = false
        loadErrorMessage = nil
        pdfDoc = nil
        zipReader = nil
        cbzImageEntries = []
        epubChapters = []
        chapters = []
        searchMatchPages = []
        pdfSearchSelections = []
        searchHitCursor = 0
        pdfSearchToken &+= 1
        currentPageIndex = 0
        totalPages = 0
        renderedLeftImage = nil
        renderedRightImage = nil

        let url = primaryURL
        if ICloudPlatformService.isDataless(path: url.path) {
            loadErrorMessage = TroveL10n.t("icloud.dataless.stub_notice", fallback: "此文件目前仅存储在 iCloud 云端，请先下载原文件后再预览")
            isLoading = false
            return
        }
        let ext = AssetTaxonomy.normalizeExt(context.ext.isEmpty ? url.pathExtension : context.ext)
        let itemId = context.itemId
        let requestedInitialPage = initialPage
        let saved = BookReadingProgressStore.shared.load(itemId: itemId)

        if let saved {
            isSpreadMode = saved.isSpreadMode
            isRTL = saved.isRTL
            coverSolo = saved.coverSolo
            zoomScale = max(0.75, min(3.0, saved.zoomScale))
            zoomGestureBase = zoomScale
        } else {
            zoomScale = 1.0
            zoomGestureBase = 1.0
        }

        loadTask = Task.detached(priority: .userInitiated) {
            let kind = await MainActor.run { self.detectBookKind(ext: ext, url: url) }
            await MainActor.run { self.resolvedKind = kind }

            switch kind {
            case .unsupportedRAR, .officeQuickLook:
                await MainActor.run { self.isLoading = false }

            case .rtf:
                let attr = try? NSAttributedString(
                    url: url,
                    options: [.documentType: NSAttributedString.DocumentType.rtf],
                    documentAttributes: nil
                )
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    self.rtfAttributed = attr
                    if attr == nil {
                        self.loadErrorMessage = TroveL10n.t("book.rtf.parse_failed", fallback: "无法解析该 RTF 富文本文档")
                    }
                    self.isLoading = false
                }

            case .csv:
                let (rows, truncated) = Self.parseDelimitedFile(url: url, isTSV: ext == "tsv", maxRows: 500, maxCols: 64)
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    self.csvRows = rows
                    self.csvTruncated = truncated
                    if rows.isEmpty {
                        self.loadErrorMessage = TroveL10n.t("book.csv.empty", fallback: "表格文件为空或编码不受支持")
                    }
                    self.isLoading = false
                }

            case .pdf:
                guard let doc = PDFDocument(url: url) else {
                    await MainActor.run {
                        self.loadErrorMessage = TroveL10n.t("book.pdf.parse_failed", fallback: "无法打开或解析 PDF 文档")
                        self.isLoading = false
                    }
                    return
                }
                if doc.isLocked {
                    await MainActor.run {
                        self.pdfDoc = doc
                        self.isPDFLocked = true
                        self.isLoading = false
                    }
                    return
                }
                var toc: [ChapterItem] = []
                if let root = doc.outlineRoot {
                    Self.collectPDFOutline(node: root, doc: doc, out: &toc)
                }
                let finalToc = toc
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    self.pdfDoc = doc
                    self.totalPages = doc.pageCount
                    self.chapters = finalToc
                    let startIdx = requestedInitialPage ?? saved?.pageIndex ?? 0
                    self.currentPageIndex = self.normalizedSpreadAnchor(startIdx)
                    self.isLoading = false
                    self.renderCurrentSpread()
                }

            case .cbz:
                do {
                    let reader = try ZipArchiveReader(url: url)
                    let imgExts: Set<String> = ["jpg", "jpeg", "png", "webp", "gif", "avif", "heic", "bmp", "tif", "tiff"]
                    let pages = reader.entries
                        .filter { !$0.isDir && !$0.isSymlink && !$0.isEncrypted }
                        .filter { entry in
                            let lower = entry.name.lowercased()
                            if lower.hasPrefix("__macosx/") { return false }
                            let base = URL(fileURLWithPath: lower).lastPathComponent
                            if base.hasPrefix("._") || base.hasPrefix(".") { return false }
                            return imgExts.contains(URL(fileURLWithPath: lower).pathExtension)
                        }
                        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                    var toc: [ChapterItem] = []
                    var seenDirs = Set<String>()
                    for (i, entry) in pages.enumerated() {
                        let dir = EPUBPackageParser.parentZipDir(of: entry.name)
                        if !dir.isEmpty && dir != "." && dir != "/" && seenDirs.insert(dir).inserted {
                            toc.append(ChapterItem(id: "dir_\(i)", title: dir, pageIndex: i))
                        }
                    }
                    let finalToc = toc
                    guard !Task.isCancelled else { return }
                    await MainActor.run {
                        self.zipReader = reader
                        self.cbzImageEntries = pages
                        self.totalPages = pages.count
                        self.chapters = finalToc
                        let startIdx = requestedInitialPage ?? saved?.pageIndex ?? 0
                        self.currentPageIndex = self.normalizedSpreadAnchor(startIdx)
                        self.isLoading = false
                        self.renderCurrentSpread()
                    }
                } catch {
                    await MainActor.run {
                        self.loadErrorMessage = error.localizedDescription
                        self.isLoading = false
                    }
                }

            case .epub:
                do {
                    let reader = try ZipArchiveReader(url: url)
                    let parsed = EPUBPackageParser.parse(reader: reader)
                    guard !Task.isCancelled else { return }
                    await MainActor.run {
                        self.zipReader = reader
                        self.epubAuthor = parsed.creator
                        if parsed.hasDRM {
                            self.epubDRMReason = parsed.drmReason
                            self.isLoading = false
                            return
                        }
                        self.epubChapters = parsed.chapters
                        self.totalPages = parsed.chapters.count
                        self.chapters = parsed.toc.enumerated().map { i, t in
                            ChapterItem(id: "ep_\(i)_\(t.chapterIndex)", title: t.title, pageIndex: t.chapterIndex)
                        }
                        if saved == nil && parsed.isRTL {
                            self.isRTL = true
                        }
                        let startIdx = requestedInitialPage ?? saved?.pageIndex ?? 0
                        self.currentPageIndex = max(0, min(max(0, parsed.chapters.count - 1), startIdx))
                        self.isLoading = false
                    }
                } catch {
                    await MainActor.run {
                        self.loadErrorMessage = error.localizedDescription
                        self.isLoading = false
                    }
                }
            }
        }
    }

    private func attemptUnlockPDF() {
        guard let doc = pdfDoc, !pdfPasswordInput.isEmpty else { return }
        if doc.unlock(withPassword: pdfPasswordInput) {
            pdfUnlockError = nil
            isPDFLocked = false
            pdfPasswordInput = ""
            var toc: [ChapterItem] = []
            if let root = doc.outlineRoot {
                Self.collectPDFOutline(node: root, doc: doc, out: &toc)
            }
            chapters = toc
            totalPages = doc.pageCount
            currentPageIndex = normalizedSpreadAnchor(initialPage ?? 0)
            renderCurrentSpread()
        } else {
            pdfUnlockError = TroveL10n.t("book.pdf.wrong_password", fallback: "密码不正确，请重试")
        }
    }

    private func stepPage(forward: Bool) {
        guard totalPages > 0 else { return }
        if resolvedKind == .epub || !isSpreadMode {
            let delta = forward ? 1 : -1
            jumpToPage(max(0, min(totalPages - 1, currentPageIndex + delta)))
            return
        }
        let pair = spreadIndices(for: currentPageIndex)
        if forward {
            let nextIdx = (pair.second ?? pair.first) + 1
            guard nextIdx < totalPages else { return }
            jumpToPage(nextIdx)
        } else {
            guard pair.first > 0 else { return }
            if coverSolo && pair.first == 1 {
                jumpToPage(0)
            } else {
                jumpToPage(max(0, pair.first - 2))
            }
        }
    }

    private func jumpToPage(_ idx: Int) {
        guard totalPages > 0 else { return }
        let clamped = max(0, min(totalPages - 1, idx))
        let target = resolvedKind == .epub ? clamped : normalizedSpreadAnchor(clamped)
        if target != currentPageIndex {
            currentPageIndex = target
            pdfNavigationToken &+= 1
            renderCurrentSpread()
            persistReadingProgress()
        } else if resolvedKind == .pdf {
            pdfNavigationToken &+= 1
        }
    }

    private func persistReadingProgress() {
        guard isPagedVisualBook, totalPages > 0, !context.itemId.isEmpty else { return }
        BookReadingProgressStore.shared.save(
            BookReadingProgress(
                pageIndex: currentPageIndex,
                isSpreadMode: isSpreadMode,
                isRTL: isRTL,
                coverSolo: coverSolo,
                zoomScale: zoomScale,
                updatedAt: Date().timeIntervalSince1970
            ),
            forItemId: context.itemId
        )
    }

    private func renderCurrentSpread() {
        // PDF now renders natively via NativeSpreadPDFView (preserving text selection, links, and search highlights);
        // only CBZ needs rasterized spread images.
        guard resolvedKind == .cbz, totalPages > 0 else { return }
        renderTask?.cancel()
        let pair = spreadIndices(for: currentPageIndex)
        let leftIdx = pair.first
        let rightIdx = pair.second
        let kind = resolvedKind
        let doc = pdfDoc
        let reader = zipReader
        let entries = cbzImageEntries
        let renderEdge: CGFloat = zoomScale > 1.4 ? 2400 : 1800

        renderTask = Task.detached(priority: .userInitiated) {
            let leftCG = Self.renderPageCGImage(index: leftIdx, kind: kind, pdfDoc: doc, reader: reader, cbzEntries: entries, maxEdge: renderEdge)
            let rightCG = rightIdx.flatMap { Self.renderPageCGImage(index: $0, kind: kind, pdfDoc: doc, reader: reader, cbzEntries: entries, maxEdge: renderEdge) }
            guard !Task.isCancelled else { return }
            await MainActor.run {
                self.renderedLeftImage = leftCG
                self.renderedRightImage = rightCG
            }
        }
    }

    private func runKeywordSearch() {
        searchTask?.cancel()
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else {
            searchMatchPages = []
            pdfSearchSelections = []
            searchHitCursor = 0
            pdfSearchToken &+= 1
            isSearching = false
            return
        }
        guard isPagedVisualBook else { return }

        isSearching = true
        let kind = resolvedKind
        let doc = pdfDoc
        let cbz = cbzImageEntries
        let epubs = epubChapters

        searchTask = Task.detached(priority: .userInitiated) {
            var hits: [Int] = []
            var pdfSels: [PDFSelection] = []
            switch kind {
            case .pdf:
                if let doc {
                    let selections = doc.findString(q, withOptions: .caseInsensitive)
                    pdfSels = Array(selections.prefix(400))
                    var seen = Set<Int>()
                    for sel in pdfSels {
                        if Task.isCancelled { return }
                        if let page = sel.pages.first {
                            let idx = doc.index(for: page)
                            if idx >= 0 && seen.insert(idx).inserted {
                                hits.append(idx)
                            }
                        }
                    }
                    hits.sort()
                }
            case .cbz:
                let low = q.lowercased()
                for (i, e) in cbz.enumerated() where e.name.lowercased().contains(low) {
                    hits.append(i)
                }
            case .epub:
                let low = q.lowercased()
                for (i, ch) in epubs.enumerated()
                where ch.title.lowercased().contains(low) || ch.plainText.lowercased().contains(low) {
                    hits.append(i)
                }
            default:
                break
            }
            guard !Task.isCancelled else { return }
            let finalHits = hits
            let finalSels = pdfSels
            await MainActor.run {
                self.isSearching = false
                self.searchMatchPages = finalHits
                self.pdfSearchSelections = finalSels
                self.searchHitCursor = 0
                self.pdfSearchToken &+= 1
                if kind == .pdf {
                    if let firstSel = finalSels.first,
                       let page = firstSel.pages.first,
                       let doc = self.pdfDoc
                    {
                        let pIdx = doc.index(for: page)
                        if pIdx >= 0 {
                            self.currentPageIndex = self.normalizedSpreadAnchor(pIdx)
                        }
                    } else {
                        self.onToast?(TroveL10n.f("book.search_not_found", fallback: "未在文档中找到「%@」", q), .info)
                    }
                } else if let first = finalHits.first {
                    self.jumpToPage(first)
                } else {
                    self.onToast?(TroveL10n.f("book.search_not_found", fallback: "未在文档中找到「%@」", q), .info)
                }
            }
        }
    }

    private func stepSearchHit(_ delta: Int) {
        if resolvedKind == .pdf {
            guard !pdfSearchSelections.isEmpty else { return }
            searchHitCursor = ((searchHitCursor + delta) % pdfSearchSelections.count + pdfSearchSelections.count) % pdfSearchSelections.count
            pdfSearchToken &+= 1
            if let page = pdfSearchSelections[searchHitCursor].pages.first, let doc = pdfDoc {
                let pIdx = doc.index(for: page)
                if pIdx >= 0 {
                    currentPageIndex = normalizedSpreadAnchor(pIdx)
                }
            }
            return
        }
        guard !searchMatchPages.isEmpty else { return }
        searchHitCursor = ((searchHitCursor + delta) % searchMatchPages.count + searchMatchPages.count) % searchMatchPages.count
        jumpToPage(searchMatchPages[searchHitCursor])
    }

    private func excerptPageToMoodboard(pageIdx: Int) {
        guard totalPages > 0, pageIdx >= 0, pageIdx < totalPages else { return }
        isExcerpting = true
        let kind = resolvedKind
        let doc = pdfDoc
        let reader = zipReader
        let entries = cbzImageEntries
        let epubCh = epubChapters.indices.contains(pageIdx) ? epubChapters[pageIdx] : nil
        let title = bookTitle
        let itemId = context.itemId

        Task.detached(priority: .userInitiated) {
            let cg: CGImage?
            if kind == .epub, let epubCh {
                cg = Self.renderEpubTextPageCGImage(title: epubCh.title, body: epubCh.plainText)
            } else {
                cg = Self.renderPageCGImage(index: pageIdx, kind: kind, pdfDoc: doc, reader: reader, cbzEntries: entries, maxEdge: 1800)
            }
            await MainActor.run {
                self.isExcerpting = false
                guard let cg else {
                    self.onToast?(TroveL10n.t("book.excerpt_render_failed", fallback: "渲染本页摘录图失败"), .warning)
                    return
                }
                if MoodboardPageExcerptService.addPageExcerpt(
                    cgImage: cg,
                    bookItemId: itemId,
                    bookTitle: title,
                    pageNumber: pageIdx + 1,
                    appState: self.appState
                ) != nil {
                    self.onToast?(
                        TroveL10n.f("book.excerpt_saved", fallback: "已摘录第 %d 页到情绪板（支持双向回跳原书）", pageIdx + 1),
                        .success
                    )
                } else {
                    self.onToast?(TroveL10n.t("book.excerpt_save_failed", fallback: "保存摘录页到情绪板失败"), .warning)
                }
            }
        }
    }

    // MARK: - Pure Static Rendering & Parsing Helpers

    private nonisolated static func collectPDFOutline(node: PDFOutline, doc: PDFDocument, out: inout [ChapterItem]) {
        for i in 0..<node.numberOfChildren {
            guard let child = node.child(at: i) else { continue }
            let targetPage: PDFPage? = child.destination?.page
                ?? (child.action as? PDFActionGoTo)?.destination.page
            if let label = child.label?.trimmingCharacters(in: .whitespacesAndNewlines),
               !label.isEmpty,
               let page = targetPage
            {
                let idx = doc.index(for: page)
                if idx >= 0 {
                    out.append(ChapterItem(id: "pdf_\(out.count)_\(idx)", title: label, pageIndex: idx))
                }
            }
            if out.count < 300 {
                collectPDFOutline(node: child, doc: doc, out: &out)
            }
        }
    }

    private nonisolated static func renderPageCGImage(
        index: Int,
        kind: BookKind,
        pdfDoc: PDFDocument?,
        reader: ZipArchiveReader?,
        cbzEntries: [ZipCentralEntry],
        maxEdge: CGFloat
    ) -> CGImage? {
        switch kind {
        case .pdf:
            guard let page = pdfDoc?.page(at: index) else { return nil }
            let cropBox = page.bounds(for: .cropBox)
            let box = (cropBox.width > 1 && cropBox.height > 1) ? cropBox : page.bounds(for: .mediaBox)
            guard box.width > 1 && box.height > 1 else { return nil }

            let rot = ((page.rotation % 360) + 360) % 360
            let displaySize = (rot == 90 || rot == 270)
                ? CGSize(width: box.height, height: box.width)
                : box.size
            let scale = min(3.0, maxEdge / max(displaySize.width, displaySize.height))
            let w = max(64, Int((displaySize.width * scale).rounded()))
            let h = max(64, Int((displaySize.height * scale).rounded()))
            let p3 = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
            let info = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: p3, bitmapInfo: info) else {
                return nil
            }
            ctx.setFillColor(CGColor(colorSpace: p3, components: [1, 1, 1, 1])!)
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
            ctx.scaleBy(x: scale, y: scale)
            let targetBox: PDFDisplayBox = (cropBox.width > 1 && cropBox.height > 1) ? .cropBox : .mediaBox
            ctx.concatenate(page.transform(for: targetBox))
            page.draw(with: targetBox, to: ctx)
            return ctx.makeImage()

        case .cbz:
            guard let reader, cbzEntries.indices.contains(index),
                  let data = try? reader.extract(cbzEntries[index], maxBytes: 32 * 1024 * 1024),
                  let src = CGImageSourceCreateWithData(data as CFData, nil)
            else { return nil }
            let opts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: Int(maxEdge),
                kCGImageSourceShouldCacheImmediately: true,
            ]
            return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
                ?? CGImageSourceCreateImageAtIndex(src, 0, nil)

        default:
            return nil
        }
    }

    private nonisolated static func renderEpubTextPageCGImage(title: String, body: String) -> CGImage? {
        let w = 960
        let h = 1280
        let p3 = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
        let info = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: p3, bitmapInfo: info) else {
            return nil
        }
        ctx.setFillColor(CGColor(colorSpace: p3, components: [0.97, 0.96, 0.93, 1.0])!)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))

        ctx.translateBy(x: 0, y: CGFloat(h))
        ctx.scaleBy(x: 1, y: -1)
        let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: true)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = nsCtx
        let titleAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 28, weight: .bold),
            .foregroundColor: NSColor(white: 0.12, alpha: 1.0),
        ]
        (title as NSString).draw(in: CGRect(x: 56, y: 56, width: w - 112, height: 60), withAttributes: titleAttrs)
        let bodyAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 20, weight: .regular),
            .foregroundColor: NSColor(white: 0.20, alpha: 1.0),
        ]
        (String(body.prefix(1600)) as NSString).draw(in: CGRect(x: 56, y: 128, width: w - 112, height: h - 184), withAttributes: bodyAttrs)
        NSGraphicsContext.restoreGraphicsState()
        return ctx.makeImage()
    }

    private nonisolated static let htmlStyleScriptRegex = try? NSRegularExpression(pattern: #"(?is)<(?:style|script)[^>]*>.*?</(?:style|script)>"#)
    private nonisolated static let htmlBlockBreakRegex = try? NSRegularExpression(pattern: #"(?i)</?(?:p|div|br|h[1-6]|li|tr)[^>]*>"#)
    private nonisolated static let htmlStripTagRegex = try? NSRegularExpression(pattern: #"<[^>]+>"#)
    private nonisolated static let htmlNumericEntityRegex = try? NSRegularExpression(pattern: #"&#(?:x([0-9A-Fa-f]{1,6})|([0-9]{1,7}));"#)

    nonisolated static func stripHTMLToPlainText(_ html: String) -> String {
        var s = html
        if let styleRe = htmlStyleScriptRegex {
            s = styleRe.stringByReplacingMatches(in: s, range: NSRange(location: 0, length: (s as NSString).length), withTemplate: "")
        }
        if let brRe = htmlBlockBreakRegex {
            s = brRe.stringByReplacingMatches(in: s, range: NSRange(location: 0, length: (s as NSString).length), withTemplate: "\n")
        }
        if let tagRe = htmlStripTagRegex {
            s = tagRe.stringByReplacingMatches(in: s, range: NSRange(location: 0, length: (s as NSString).length), withTemplate: "")
        }
        s = decodeHTMLEntities(s)
        let lines = s.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        return lines.joined(separator: "\n\n")
    }

    nonisolated static func decodeHTMLEntities(_ input: String) -> String {
        var s = input
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&mdash;", with: "—")
            .replacingOccurrences(of: "&ndash;", with: "–")
            .replacingOccurrences(of: "&hellip;", with: "…")
        // Decode decimal (&#8212;) and hex (&#x2014;) numeric HTML entities
        if let numRe = htmlNumericEntityRegex {
            let ns = s as NSString
            let matches = numRe.matches(in: s, range: NSRange(location: 0, length: ns.length))
            if !matches.isEmpty {
                var mutable = s
                for m in matches.reversed() {
                    let codePoint: UInt32?
                    if m.range(at: 1).location != NSNotFound {
                        codePoint = UInt32(ns.substring(with: m.range(at: 1)), radix: 16)
                    } else if m.range(at: 2).location != NSNotFound {
                        codePoint = UInt32(ns.substring(with: m.range(at: 2)), radix: 10)
                    } else {
                        codePoint = nil
                    }
                    if let cp = codePoint, let scalar = UnicodeScalar(cp),
                       let r = Range(m.range, in: mutable)
                    {
                        mutable.replaceSubrange(r, with: String(scalar))
                    }
                }
                s = mutable
            }
        }
        return s.replacingOccurrences(of: "&amp;", with: "&")
    }

    private nonisolated static func parseDelimitedFile(
        url: URL,
        isTSV: Bool,
        maxRows: Int,
        maxCols: Int
    ) -> (rows: [[String]], truncated: Bool) {
        guard !ICloudPlatformService.isDataless(path: url.path),
              let fh = try? FileHandle(forReadingFrom: url)
        else { return ([], false) }
        defer { try? fh.close() }
        // Bound read to 1 MiB for fast table preview
        let maxRead = 1024 * 1024
        guard let data = try? fh.read(upToCount: maxRead), !data.isEmpty else { return ([], false) }
        let fileSize = (try? fh.seekToEnd()) ?? UInt64(data.count)
        let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) ?? ""
        let sep: Character = isTSV ? "\t" : ","

        var rows: [[String]] = []
        var curRow: [String] = []
        var curField = ""
        var inQuotes = false
        var truncated = fileSize > UInt64(maxRead)
        let chars = Array(text)
        var i = 0

        while i < chars.count {
            let c = chars[i]
            if inQuotes {
                if c == "\"" {
                    if i + 1 < chars.count && chars[i + 1] == "\"" {
                        curField.append("\"")
                        i += 2
                        continue
                    }
                    inQuotes = false
                } else {
                    curField.append(c)
                }
            } else {
                if c == "\"" && curField.isEmpty {
                    inQuotes = true
                } else if c == sep {
                    if curRow.count < maxCols { curRow.append(curField) } else { truncated = true }
                    curField = ""
                } else if c == "\r" || c == "\n" {
                    if c == "\r" && i + 1 < chars.count && chars[i + 1] == "\n" { i += 1 }
                    if curRow.count < maxCols { curRow.append(curField) }
                    if !curRow.isEmpty && !(curRow.count == 1 && curRow[0].isEmpty) {
                        rows.append(curRow)
                        if rows.count >= maxRows {
                            truncated = true
                            break
                        }
                    }
                    curRow = []
                    curField = ""
                } else {
                    curField.append(c)
                }
            }
            i += 1
        }
        if rows.count < maxRows && (!curField.isEmpty || !curRow.isEmpty) {
            if curRow.count < maxCols { curRow.append(curField) }
            rows.append(curRow)
        }
        return (rows, truncated)
    }
}

private extension Double {
    func rounded(toPlaces places: Int) -> Double {
        let p = pow(10.0, Double(places))
        return (self * p).rounded() / p
    }
}
