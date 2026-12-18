import AppKit
import Foundation
import ImageIO
import PDFKit
import SwiftUI

// MARK: - Archive Entry Model

struct ArchiveEntryItem: Identifiable, Hashable, Sendable {
    var id: String { path }
    let path: String
    let fileName: String
    let dirPath: String
    let ext: String
    let sizeBytes: Int64
    let compressedBytes: Int64
    let isDir: Bool
    let isEncrypted: Bool
    let isSymlink: Bool

    init(
        path: String,
        sizeBytes: Int64 = 0,
        compressedBytes: Int64 = 0,
        isDir: Bool = false,
        isEncrypted: Bool = false,
        isSymlink: Bool = false
    ) {
        let clean = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        self.path = clean
        let url = URL(fileURLWithPath: clean)
        self.fileName = url.lastPathComponent
        let parent = url.deletingLastPathComponent().path
        self.dirPath = (parent == "." || parent == "/") ? "" : parent
        self.ext = url.pathExtension.lowercased()
        self.sizeBytes = max(0, sizeBytes)
        self.compressedBytes = max(0, compressedBytes)
        self.isDir = isDir
        self.isEncrypted = isEncrypted
        self.isSymlink = isSymlink
    }
}

// MARK: - Hierarchical Tree Row Model

private struct ArchiveTreeRow: Identifiable, Hashable {
    enum Kind: Hashable {
        case folder(dirPath: String, name: String, fileCount: Int, totalBytes: Int64)
        case file(ArchiveEntryItem)
    }

    let id: String
    let depth: Int
    let kind: Kind
}

// MARK: - Phase 4 D8 Read-Only Archive Browser & Controlled External Extractor

struct ArchiveBrowserStageView: View {
    @ObservedObject var appState: AppState
    let context: AssetStageContext
    let primaryURL: URL?
    var onToast: ((String, ToastSeverity) -> Void)? = nil

    private enum InnerPreview {
        case none
        case loading
        case image(NSImage)
        case textCode(lines: [AttributedString], truncated: Bool, langName: String)
        case pdfPage(image: NSImage, pageCount: Int)
        case svgRejected
        case encrypted
        case symlink
        case tooLarge(Int64)
        case binaryFallback
    }

    private static let unsupportedNonZipExts: Set<String> = ["7z", "rar", "ace", "cab", "iso", "dmg"]
    private static let textPreviewExts: Set<String> = [
        "txt", "md", "markdown", "json", "jsonl", "xml", "plist", "yaml", "yml", "toml", "ini", "cfg", "conf",
        "csv", "tsv", "log", "srt", "vtt", "ass", "swift", "rs", "js", "jsx", "ts", "tsx", "mjs", "cjs",
        "py", "rb", "go", "java", "kt", "c", "h", "cpp", "cc", "hpp", "m", "mm", "cs", "php", "lua", "zig",
        "sh", "zsh", "bash", "sql", "html", "htm", "xhtml", "css", "scss", "less",
        "glsl", "frag", "vert", "metal", "msl", "wgsl", "hlsl", "obj", "mtl", "usda", "prompt", "env",
    ]
    private nonisolated static let maxTextPreviewBytes = 256 * 1024

    @Environment(\.colorScheme) private var colorScheme

    @ViewState private var entries: [ArchiveEntryItem] = []
    @ViewState private var totalEntriesReported: Int = 0
    @ViewState private var isTruncated: Bool = false
    @ViewState private var cachedReader: ZipArchiveReader? = nil
    @ViewState private var unsupportedFormatExt: String? = nil
    @ViewState private var loadErrorText: String? = nil

    @ViewState private var searchQuery: String = ""
    @ViewState private var selectedExtFilter: String? = nil
    @ViewState private var expandedFolders: Set<String> = []
    @ViewState private var treeModeEnabled: Bool = true
    @ViewState private var selectedEntryPath: String? = nil
    @ViewState private var innerPreview: InnerPreview = .none
    @ViewState private var isLoading: Bool = true
    @ViewState private var isExtracting: Bool = false
    @ViewState private var loadTask: Task<Void, Never>? = nil
    @ViewState private var previewTask: Task<Void, Never>? = nil
    @FocusState private var isSearchFocused: Bool

    private var isDark: Bool { colorScheme == .dark }

    private var cardBackground: Color {
        isDark ? Color(white: 0.11).opacity(0.96) : Color(nsColor: .windowBackgroundColor).opacity(0.98)
    }

    private var surfaceFill: Color {
        isDark ? Color.black.opacity(0.36) : Color(nsColor: .textBackgroundColor)
    }

    private var chipFill: Color {
        isDark ? Color.white.opacity(0.11) : Color.black.opacity(0.065)
    }

    private var borderColor: Color {
        isDark ? Color.white.opacity(0.14) : Color.black.opacity(0.12)
    }

    private var normExt: String {
        let raw = context.ext.isEmpty ? (primaryURL?.pathExtension ?? "") : context.ext
        return AssetTaxonomy.normalizeExt(raw)
    }

    private var fileEntries: [ArchiveEntryItem] {
        entries.filter { !$0.isDir }
    }

    private var isFilteringActive: Bool {
        selectedExtFilter != nil || !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var extStats: [(ext: String, count: Int)] {
        var counts: [String: Int] = [:]
        for e in fileEntries {
            let key = e.ext.isEmpty ? "FILE" : e.ext.uppercased()
            counts[key, default: 0] += 1
        }
        return counts.sorted { a, b in
            if a.value != b.value { return a.value > b.value }
            return a.key < b.key
        }.map { (ext: $0.key, count: $0.value) }
    }

    private var filteredEntries: [ArchiveEntryItem] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return fileEntries.filter { entry in
            if let extF = selectedExtFilter {
                let norm = entry.ext.isEmpty ? "FILE" : entry.ext.uppercased()
                if norm != extF { return false }
            }
            if !q.isEmpty {
                return entry.path.lowercased().contains(q)
            }
            return true
        }
    }

    private var visibleTreeRows: [ArchiveTreeRow] {
        if !treeModeEnabled || isFilteringActive {
            return filteredEntries.prefix(2500).map {
                ArchiveTreeRow(id: "f:\($0.path)", depth: 0, kind: .file($0))
            }
        }
        return Self.buildCollapsedTreeRows(from: fileEntries, expandedFolders: expandedFolders, maxRows: 2500)
    }

    private var selectedEntry: ArchiveEntryItem? {
        guard let p = selectedEntryPath else { return nil }
        return fileEntries.first { $0.path == p }
    }

    private var totalUncompressedBytes: Int64 {
        fileEntries.reduce(Int64(0)) { acc, entry in
            let (sum, overflow) = acc.addingReportingOverflow(max(0, entry.sizeBytes))
            return overflow ? Int64.max : sum
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            headerBar

            if let unsupExt = unsupportedFormatExt {
                unsupportedArchiveCard(ext: unsupExt)
                    .frame(maxWidth: .infinity, minHeight: 340, maxHeight: 500)
            } else {
                // Extension Composition Filter Pills
                if !extStats.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            extFilterPill(
                                title: TroveL10n.f("archive.filter.all", fallback: "全部 (%d)", fileEntries.count),
                                isSelected: selectedExtFilter == nil
                            ) {
                                selectedExtFilter = nil
                            }
                            ForEach(extStats.prefix(12), id: \.ext) { stat in
                                extFilterPill(
                                    title: "\(stat.ext) · \(stat.count)",
                                    isSelected: selectedExtFilter == stat.ext
                                ) {
                                    selectedExtFilter = (selectedExtFilter == stat.ext) ? nil : stat.ext
                                }
                            }
                        }
                    }
                }

                // Search Bar + Tree/Flat Toggle + Extract Selected / Extract All Buttons
                HStack(spacing: 8) {
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField(TroveL10n.t("archive.search_placeholder", fallback: "搜索归档内文件或目录路径…"), text: $searchQuery)
                            .textFieldStyle(.plain)
                            .font(.caption)
                            .foregroundStyle(.primary)
                            .focused($isSearchFocused)
                            .onExitCommand {
                                if !searchQuery.isEmpty {
                                    searchQuery = ""
                                } else {
                                    isSearchFocused = false
                                }
                            }
                        if !searchQuery.isEmpty {
                            Button { searchQuery = "" } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .frame(minWidth: 24, minHeight: 24)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .help(TroveL10n.t("common.clear", fallback: "清除"))
                            .accessibilityLabel(TroveL10n.t("common.clear", fallback: "清除"))
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(surfaceFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(borderColor, lineWidth: 0.7)
                    )

                    if !isFilteringActive {
                        Button {
                            treeModeEnabled.toggle()
                        } label: {
                            Image(systemName: treeModeEnabled ? "list.bullet.indent" : "list.bullet")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.primary.opacity(0.88))
                                .frame(width: 28, height: 26)
                                .background(chipFill, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(treeModeEnabled
                            ? TroveL10n.t("archive.switch_flat", fallback: "切换为平铺列表")
                            : TroveL10n.t("archive.switch_tree", fallback: "切换为折叠目录树"))
                        .help(treeModeEnabled
                            ? TroveL10n.t("archive.switch_flat", fallback: "切换为平铺列表")
                            : TroveL10n.t("archive.switch_tree", fallback: "切换为折叠目录树"))
                    }

                    Button {
                        let archiveLabel = primaryURL?.deletingPathExtension().lastPathComponent
                            ?? (context.name.isEmpty ? "Archive" : context.name)
                        extractScopeToExternalDirectory(folderPrefix: nil, scopeLabel: archiveLabel)
                    } label: {
                        Label(TroveL10n.t("archive.extract_all", fallback: "提取全部…"), systemImage: "tray.and.arrow.up")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(canExtractArchive ? .primary : .secondary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(chipFill, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(!canExtractArchive || isExtracting)
                    .help(TroveL10n.t("archive.extract_all_help", fallback: "选择库外目标文件夹，安全提取整个归档（自动拦截 zip-slip 与符号链接）"))

                    Button {
                        if let entry = selectedEntry {
                            extractEntryToExternalDirectory(entry)
                        }
                    } label: {
                        HStack(spacing: 5) {
                            if isExtracting {
                                ProgressView().controlSize(.mini).tint(.white)
                            } else {
                                Image(systemName: "arrow.up.doc")
                                    .font(.caption.weight(.semibold))
                            }
                            Text(TroveL10n.t("archive.extract_selected", fallback: "提取所选文件…"))
                                .font(.caption.weight(.semibold))
                        }
                        .foregroundStyle(canExtractSelected ? .white : .secondary)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .background(
                            canExtractSelected ? Color.accentColor : chipFill,
                            in: Capsule()
                        )
                    }
                    .buttonStyle(.plain)
                    .disabled(!canExtractSelected || isExtracting)
                    .help(TroveL10n.t("archive.extract_help", fallback: "选择库外目标文件夹，安全提取单个文件（绝不静默写入原位目录）"))
                }

                // Split Collapsible Folder Tree + Bounded Multi-Format Inner Preview
                HStack(spacing: 12) {
                    entryListPane
                        .frame(maxWidth: .infinity, maxHeight: .infinity)

                    previewSidebarPane
                        .frame(width: 310)
                        .frame(maxHeight: .infinity)
                }
                .frame(minHeight: 330, maxHeight: 490)
            }
        }
        .padding(20)
        .frame(maxWidth: 1020, maxHeight: 690)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(cardBackground)
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(borderColor, lineWidth: 1)
                )
        )
        .shadow(color: .black.opacity(isDark ? 0.45 : 0.18), radius: 28, y: 12)
        .onAppear { loadArchiveManifest() }
        .troveOnChange(of: context.itemId) { _, _ in loadArchiveManifest() }
        .troveOnChange(of: primaryURL) { _, _ in loadArchiveManifest() }
        .troveOnChange(of: selectedEntryPath) { _, next in
            loadPreviewForEntry(next)
        }
        .background(
            Button("") { isSearchFocused = true }
                .keyboardShortcut("f", modifiers: .command)
                .frame(width: 0, height: 0)
                .opacity(0)
                .accessibilityHidden(true)
        )
        .troveOnKeyPress(.upArrow) {
            stepArchiveSelection(delta: -1)
        }
        .troveOnKeyPress(.downArrow) {
            stepArchiveSelection(delta: 1)
        }
        .onReceive(NotificationCenter.default.publisher(for: .troveLightboxEscapePressed)) { note in
            guard let box = note.object as? LightboxEscapeConsumeBox, !box.consumed else { return }
            if !searchQuery.isEmpty {
                searchQuery = ""
                isSearchFocused = false
                box.consumed = true
            } else if selectedExtFilter != nil {
                selectedExtFilter = nil
                box.consumed = true
            } else if isSearchFocused {
                isSearchFocused = false
                box.consumed = true
            }
        }
        .onDisappear {
            loadTask?.cancel()
            previewTask?.cancel()
            cachedReader = nil
        }
    }

    private func stepArchiveSelection(delta: Int) -> TroveKeyPressResult {
        guard !isSearchFocused else { return .ignored }
        let items = filteredEntries.filter { !$0.isDir }
        guard !items.isEmpty else { return .ignored }
        if let cur = selectedEntryPath, let idx = items.firstIndex(where: { $0.path == cur }) {
            let nextIdx = max(0, min(items.count - 1, idx + delta))
            selectedEntryPath = items[nextIdx].path
        } else {
            selectedEntryPath = items.first?.path
        }
        return .handled
    }

    private var canExtractSelected: Bool {
        guard let sel = selectedEntry else { return false }
        return !sel.isDir && !sel.isSymlink && !sel.isEncrypted
    }

    private var canExtractArchive: Bool {
        cachedReader != nil && !fileEntries.isEmpty
    }

    private var headerBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "doc.zipper")
                .font(.title3.weight(.semibold))
                .foregroundStyle(.teal)

            VStack(alignment: .leading, spacing: 2) {
                Text(context.name.isEmpty ? (primaryURL?.lastPathComponent ?? "Archive") : context.name)
                    .font(.headline)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                HStack(spacing: 6) {
                    Text(normExt.uppercased())
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(.teal)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Color.teal.opacity(0.18), in: Capsule())

                    if unsupportedFormatExt == nil {
                        if isTruncated && totalEntriesReported > fileEntries.count {
                            Text(TroveL10n.f("archive.count_truncated", fallback: "已载入 %d / 共 %d 项", fileEntries.count, totalEntriesReported))
                                .font(.caption2.monospacedDigit().weight(.semibold))
                                .foregroundStyle(.orange)
                        } else {
                            Text(TroveL10n.f("archive.file_count", fallback: "%d 个文件", fileEntries.count))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }

                        if totalUncompressedBytes > 0 {
                            Text("· \(TroveFormat.bytes(totalUncompressedBytes))")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Text(TroveL10n.t("archive.readonly_badge", fallback: "· 只读透视（0 字节静默解压）"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            Spacer()
        }
    }

    private func unsupportedArchiveCard(ext: String) -> some View {
        let upper = ext.uppercased()
        return VStack(spacing: 14) {
            Image(systemName: "archivebox.fill")
                .font(.system(size: 38))
                .foregroundStyle(.orange)
            Text(TroveL10n.f("archive.unsupported.title", fallback: "暂不支持内置透视 .%@ 归档格式", upper))
                .font(.headline)
                .foregroundStyle(.primary)
            Text(
                TroveL10n.f(
                    "archive.unsupported.detail",
                    fallback: "内置归档浏览器支持 ZIP / ZIP64（.zip / .cbz / .epub / .eaglepack / .trovepack）。对于 .%@ 压缩包，请使用默认归档应用打开。",
                    upper
                )
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: 480)

            if let url = primaryURL {
                HStack(spacing: 10) {
                    Button {
                        NSWorkspace.shared.open(url)
                    } label: {
                        Label(TroveL10n.t("common.open_default_app", fallback: "默认应用打开"), systemImage: "arrow.up.forward.app")
                            .font(.caption.weight(.medium))
                    }
                    .buttonStyle(.borderedProminent)

                    Button {
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    } label: {
                        Label(TroveL10n.t("common.reveal_finder", fallback: "在 Finder 中显示"), systemImage: "folder")
                            .font(.caption.weight(.medium))
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
        .padding(24)
        .background(surfaceFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(borderColor, lineWidth: 0.75)
        )
    }

    private var entryListPane: some View {
        let rows = visibleTreeRows
        return VStack(spacing: 0) {
            if isLoading {
                ProgressView(TroveL10n.t("archive.loading", fallback: "正在读取归档目录树…"))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if rows.isEmpty {
                VStack(spacing: 6) {
                    Text(loadErrorText ?? (fileEntries.isEmpty
                        ? TroveL10n.t("archive.empty", fallback: "归档内无可读条目")
                        : TroveL10n.t("archive.no_matches", fallback: "无匹配条目")))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView(.vertical, showsIndicators: true) {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(rows) { row in
                            treeRowView(row)
                        }
                    }
                    .padding(6)
                }
            }

            if isTruncated {
                HStack(spacing: 6) {
                    Image(systemName: "info.circle").font(.caption2)
                    Text(TroveL10n.f("archive.truncated_footer", fallback: "大型归档已截断显示前 %d / %d 项条目", fileEntries.count, totalEntriesReported))
                        .font(.caption2)
                    Spacer()
                }
                .foregroundStyle(.orange)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Color.orange.opacity(0.12))
            }
        }
        .background(surfaceFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(borderColor, lineWidth: 0.75)
        )
    }

    @ViewBuilder
    private func treeRowView(_ row: ArchiveTreeRow) -> some View {
        let indent = CGFloat(min(row.depth, 8)) * 14.0
        switch row.kind {
        case .folder(let dirPath, let name, let fileCount, let totalBytes):
            let isExpanded = expandedFolders.contains(dirPath)
            Button {
                if isExpanded {
                    expandedFolders.remove(dirPath)
                } else {
                    expandedFolders.insert(dirPath)
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 12)
                    Image(systemName: isExpanded ? "folder.fill" : "folder")
                        .font(.caption)
                        .foregroundStyle(.yellow)
                        .frame(width: 16)
                    Text(name)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text("(\(fileCount))")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    if totalBytes > 0 {
                        Text(TroveFormat.bytes(totalBytes))
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.leading, 8 + indent)
                .padding(.trailing, 9)
                .padding(.vertical, 5)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .contextMenu {
                Button {
                    extractScopeToExternalDirectory(folderPrefix: dirPath, scopeLabel: name)
                } label: {
                    Label(TroveL10n.t("archive.extract_folder", fallback: "提取此文件夹…"), systemImage: "folder.badge.plus")
                }
                .disabled(!canExtractArchive || isExtracting)
            }

        case .file(let entry):
            let isSel = selectedEntryPath == entry.path
            Button {
                selectedEntryPath = entry.path
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: entry.isSymlink ? "link" : (entry.isEncrypted ? "lock.fill" : AssetTaxonomy.sfSymbol(forExt: entry.ext)))
                        .font(.caption)
                        .foregroundStyle(entry.isSymlink || entry.isEncrypted ? .orange : (isSel ? .white : .teal))
                        .frame(width: 16)

                    VStack(alignment: .leading, spacing: 1) {
                        Text(entry.fileName)
                            .font(.caption.weight(isSel ? .semibold : .regular))
                            .foregroundStyle(isSel ? .white : .primary)
                            .lineLimit(1)
                        if (!treeModeEnabled || isFilteringActive) && !entry.dirPath.isEmpty {
                            Text(entry.dirPath)
                                .font(.system(size: 9.5, design: .monospaced))
                                .foregroundStyle(isSel ? .white.opacity(0.8) : .secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }

                    Spacer(minLength: 4)

                    if entry.isEncrypted {
                        Text(TroveL10n.t("archive.badge.encrypted", fallback: "加密"))
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.orange)
                    } else if entry.isSymlink {
                        Text(TroveL10n.t("archive.badge.symlink", fallback: "软链"))
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.orange)
                    }

                    if entry.sizeBytes > 0 {
                        Text(TroveFormat.bytes(entry.sizeBytes))
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(isSel ? .white.opacity(0.85) : .secondary)
                    }
                }
                .padding(.leading, (treeModeEnabled && !isFilteringActive ? 20 : 9) + indent)
                .padding(.trailing, 9)
                .padding(.vertical, 5)
                .background(
                    isSel ? Color.accentColor.opacity(0.85) : Color.clear,
                    in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    private var previewSidebarPane: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(TroveL10n.t("archive.preview_header", fallback: "内嵌预览"))
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            ZStack {
                switch innerPreview {
                case .loading:
                    ProgressView()

                case .image(let img):
                    Image(nsImage: img)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .padding(8)

                case .pdfPage(let img, let pages):
                    VStack(spacing: 6) {
                        Image(nsImage: img)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .padding(6)
                        Text(TroveL10n.f("archive.preview.pdf_pages", fallback: "PDF 第 1 页（共 %d 页）", pages))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .padding(.bottom, 6)
                    }

                case .textCode(let lines, let truncated, let langName):
                    VStack(alignment: .leading, spacing: 0) {
                        HStack {
                            Text(langName)
                                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(.mint)
                            Spacer()
                            if truncated {
                                Text("≤256 KB")
                                    .font(.system(size: 9, design: .monospaced))
                                    .foregroundStyle(.orange)
                            }
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(chipFill)

                        ScrollView([.vertical, .horizontal]) {
                            LazyVStack(alignment: .leading, spacing: 1.5) {
                                ForEach(Array(lines.prefix(220).enumerated()), id: \.offset) { _, line in
                                    Text(line)
                                        .font(.system(size: 10.5, design: .monospaced))
                                        .textSelection(.enabled)
                                        .fixedSize(horizontal: true, vertical: false)
                                }
                            }
                            .padding(8)
                        }
                    }

                case .svgRejected:
                    VStack(spacing: 6) {
                        Image(systemName: "shield.slash.fill").font(.title2).foregroundStyle(.orange)
                        Text(TroveL10n.t("archive.preview.svg_blocked", fallback: "SVGSanitizer 已拦截不安全 SVG"))
                            .font(.caption2).foregroundStyle(.orange).multilineTextAlignment(.center)
                    }
                    .padding(12)

                case .encrypted:
                    VStack(spacing: 6) {
                        Image(systemName: "lock.fill").font(.title2).foregroundStyle(.orange)
                        Text(TroveL10n.t("archive.preview.encrypted", fallback: "加密条目，无法只读预览"))
                            .font(.caption2).foregroundStyle(.orange).multilineTextAlignment(.center)
                    }
                    .padding(12)

                case .symlink:
                    VStack(spacing: 6) {
                        Image(systemName: "link.badge.plus").font(.title2).foregroundStyle(.orange)
                        Text(TroveL10n.t("archive.preview.symlink", fallback: "已安全拦截符号链接，禁止预览与提取"))
                            .font(.caption2).foregroundStyle(.orange).multilineTextAlignment(.center)
                    }
                    .padding(12)

                case .tooLarge(let sz):
                    VStack(spacing: 6) {
                        Image(systemName: "doc.fill").font(.title2).foregroundStyle(.secondary)
                        Text(TroveL10n.f("archive.preview.too_large", fallback: "文件较大（%@），请提取后查看", TroveFormat.bytes(sz)))
                            .font(.caption2).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    }
                    .padding(12)

                case .binaryFallback, .none:
                    if let sel = selectedEntry {
                        VStack(spacing: 8) {
                            Image(systemName: AssetTaxonomy.sfSymbol(forExt: sel.ext))
                                .font(.largeTitle)
                                .foregroundStyle(.teal)
                            Text(sel.fileName)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.primary)
                                .lineLimit(2)
                                .multilineTextAlignment(.center)
                        }
                        .padding(12)
                    } else {
                        Text(TroveL10n.t("archive.select_hint", fallback: "选择左侧条目查看预览或提取"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(surfaceFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(borderColor.opacity(0.6), lineWidth: 0.6)
            )
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

            if let sel = selectedEntry {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(alignment: .top, spacing: 6) {
                        Text(sel.path)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.primary.opacity(0.8))
                            .lineLimit(2)
                        Spacer(minLength: 4)
                        Button {
                            TrovePasteboard.copy(sel.path)
                            onToast?(TroveL10n.t("archive.copied_path_toast", fallback: "已复制归档内路径"), .info)
                        } label: {
                            Image(systemName: "doc.on.doc")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help(TroveL10n.t("archive.copy_path_help", fallback: "复制归档内路径"))
                        .accessibilityLabel(TroveL10n.t("archive.copy_path_help", fallback: "复制归档内路径"))

                        if case .textCode(let lines, _, _) = innerPreview, !lines.isEmpty {
                            Button {
                                let plain = lines.map { String($0.characters) }.joined(separator: "\n")
                                TrovePasteboard.copy(plain)
                                onToast?(TroveL10n.t("archive.copied_preview_toast", fallback: "已复制文本预览"), .info)
                            } label: {
                                Image(systemName: "doc.on.clipboard")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .help(TroveL10n.t("archive.copy_preview_help", fallback: "复制文本预览内容"))
                            .accessibilityLabel(TroveL10n.t("archive.copy_preview_help", fallback: "复制文本预览内容"))
                        }
                    }
                    if sel.sizeBytes > 0 {
                        let ratioStr: String = {
                            guard sel.compressedBytes > 0 && sel.compressedBytes < sel.sizeBytes else { return "" }
                            let saved = Int((1.0 - Double(sel.compressedBytes) / Double(sel.sizeBytes)) * 100.0)
                            return TroveL10n.f("archive.compressed_ratio", fallback: " · 压缩后 %1$@ (-%2$lld%%)", TroveFormat.bytes(sel.compressedBytes), saved)
                        }()
                        Text("\(TroveFormat.bytes(sel.sizeBytes))\(ratioStr)")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .padding(12)
        .background(chipFill.opacity(0.55), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    @ViewBuilder
    private func extFilterPill(title: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .buttonStyle(.plain)
            .font(.system(size: 10.5, weight: isSelected ? .semibold : .medium, design: .monospaced))
            .foregroundStyle(isSelected ? .white : .primary.opacity(0.8))
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(isSelected ? Color.teal.opacity(0.85) : chipFill, in: Capsule())
    }

    // MARK: - Collapsible Tree Builder

    private static func buildCollapsedTreeRows(
        from files: [ArchiveEntryItem],
        expandedFolders: Set<String>,
        maxRows: Int
    ) -> [ArchiveTreeRow] {
        var dirFiles: [String: [ArchiveEntryItem]] = [:]
        var dirChildren: [String: Set<String>] = [:]
        var dirStats: [String: (count: Int, bytes: Int64)] = [:]

        for f in files {
            dirFiles[f.dirPath, default: []].append(f)
            if !f.dirPath.isEmpty {
                let comps = f.dirPath.split(separator: "/")
                var accum = ""
                for c in comps {
                    let parent = accum
                    accum = accum.isEmpty ? String(c) : "\(accum)/\(c)"
                    dirChildren[parent, default: []].insert(accum)
                    let prev = dirStats[accum] ?? (0, 0)
                    let (sum, overflow) = prev.bytes.addingReportingOverflow(max(0, f.sizeBytes))
                    dirStats[accum] = (prev.count + 1, overflow ? Int64.max : sum)
                }
            }
        }

        var rows: [ArchiveTreeRow] = []
        rows.reserveCapacity(min(files.count + dirStats.count, maxRows))

        func walk(dir: String, depth: Int) {
            guard rows.count < maxRows else { return }
            let subDirs = (dirChildren[dir] ?? []).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            for sub in subDirs {
                guard rows.count < maxRows else { return }
                let folderName = sub.split(separator: "/").last.map(String.init) ?? sub
                let st = dirStats[sub] ?? (0, 0)
                rows.append(ArchiveTreeRow(
                    id: "d:\(sub)",
                    depth: depth,
                    kind: .folder(dirPath: sub, name: folderName, fileCount: st.count, totalBytes: st.bytes)
                ))
                if expandedFolders.contains(sub) {
                    walk(dir: sub, depth: depth + 1)
                }
            }
            let directFiles = (dirFiles[dir] ?? []).sorted { $0.fileName.localizedStandardCompare($1.fileName) == .orderedAscending }
            for f in directFiles {
                guard rows.count < maxRows else { return }
                rows.append(ArchiveTreeRow(id: "f:\(f.path)", depth: depth, kind: .file(f)))
            }
        }

        walk(dir: "", depth: 0)
        return rows
    }

    // MARK: - Read-Only Manifest Loading & Bounded Multi-Format Inner Preview

    private func loadArchiveManifest() {
        loadTask?.cancel()
        previewTask?.cancel()
        isLoading = true
        entries = []
        totalEntriesReported = 0
        isTruncated = false
        cachedReader = nil
        unsupportedFormatExt = nil
        loadErrorText = nil
        selectedEntryPath = nil
        innerPreview = .none
        expandedFolders = []

        let itemId = context.itemId
        let payloadJson = context.payload?.bodyJson
        let lib = appState.libHandle
        let url = primaryURL
        let ext = normExt

        if Self.unsupportedNonZipExts.contains(ext) {
            if let url, ZipEmbeddedDecoder.hasZipMagic(url: url) {
                // Renamed ZIP file — proceed cleanly
            } else {
                unsupportedFormatExt = ext
                isLoading = false
                return
            }
        }

        loadTask = Task.detached(priority: .userInitiated) {
            var parsed: [ArchiveEntryItem] = []
            var totalCount = 0
            var truncated = false
            var reader: ZipArchiveReader? = nil
            var errMsg: String? = nil

            // 1. Try cached in-process ZIP64 ZipArchiveReader first when local ZIP is readable
            //    (preserves full entry count, encryption/symlink flags, and caches Central Directory for instant preview!)
            if let url,
               !ICloudPlatformService.isDataless(path: url.path),
               FileManager.default.fileExists(atPath: url.path)
            {
                do {
                    let r = try ZipArchiveReader(url: url, maxEntries: 50_000)
                    reader = r
                    totalCount = r.totalCentralDirectoryEntries
                    truncated = r.wasTruncated
                    parsed = r.entries.map { e in
                        ArchiveEntryItem(
                            path: e.name,
                            sizeBytes: Int64(min(e.uncompressedSize, UInt64(Int64.max))),
                            compressedBytes: Int64(min(e.compressedSize, UInt64(Int64.max))),
                            isDir: e.isDir,
                            isEncrypted: e.isEncrypted,
                            isSymlink: e.isSymlink
                        )
                    }
                } catch let zErr as ZipDecoderError {
                    errMsg = zErr.localizedDescription
                } catch {
                    errMsg = error.localizedDescription
                }
            }

            // 2. Fallback to `archive_manifest` inline payload JSON (for virtual manifests)
            if parsed.isEmpty, let pj = payloadJson, let d = pj.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any]
            {
                let res = Self.parseEntriesWithMeta(from: obj)
                parsed = res.entries
                totalCount = res.totalEntries
                truncated = res.truncated
            }

            // 3. Fallback to `workflow_get("archive_entries:<id>")` (now backed by Rust domain_meta)
            if parsed.isEmpty, let lib, !itemId.isEmpty,
               let wf = lib.workflowGet(section: "archive_entries:\(itemId)"),
               (wf["status"] as? String) != "error"
            {
                let res = Self.parseEntriesWithMeta(from: wf)
                parsed = res.entries
                totalCount = res.totalEntries
                truncated = res.truncated
            }

            // 4. Fallback to Rust read-only `archive.list` Action (request up to 2000 entries)
            if parsed.isEmpty, let lib, !itemId.isEmpty,
               let res = lib.runAction(name: "archive.list", params: ["id": itemId, "max_entries": 2000], dryRun: false, journalDir: nil),
               (res["status"] as? String) != "error"
            {
                let parsedMeta = Self.parseEntriesWithMeta(from: res)
                parsed = parsedMeta.entries
                totalCount = parsedMeta.totalEntries
                truncated = parsedMeta.truncated
            }

            parsed.sort { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
            // Auto-expand top-level folders if there are <= 6 of them for immediate discoverability
            let topFolders = Set(parsed.compactMap { entry -> String? in
                guard !entry.dirPath.isEmpty else { return nil }
                return entry.dirPath.split(separator: "/").first.map(String.init)
            })
            let initialExpanded: Set<String> = topFolders.count <= 6 ? topFolders : []

            let finalEntries = parsed
            let finalTotal = max(totalCount, finalEntries.filter { !$0.isDir }.count)
            let finalTruncated = truncated
            let finalReader = reader
            let finalErr = finalEntries.isEmpty ? errMsg : nil

            guard !Task.isCancelled else { return }
            await MainActor.run {
                self.cachedReader = finalReader
                self.entries = finalEntries
                self.totalEntriesReported = finalTotal
                self.isTruncated = finalTruncated
                self.loadErrorText = finalErr
                self.expandedFolders = initialExpanded
                self.selectedEntryPath = finalEntries.first(where: { !$0.isDir })?.path
                self.isLoading = false
            }
        }
    }

    private func loadPreviewForEntry(_ entryPath: String?) {
        previewTask?.cancel()
        guard let entryPath, let entryItem = selectedEntry else {
            innerPreview = .none
            return
        }
        if entryItem.isSymlink {
            innerPreview = .symlink
            return
        }
        if entryItem.isEncrypted {
            innerPreview = .encrypted
            return
        }
        let reader = cachedReader
        let url = primaryURL
        let ext = entryItem.ext

        let isImage = AssetTaxonomy.imageExts.contains(ext) && ext != "svg"
        let isSVG = (ext == "svg")
        let isPDF = (ext == "pdf")
        let isText = Self.textPreviewExts.contains(ext)
        guard isImage || isSVG || isPDF || isText else {
            innerPreview = .binaryFallback
            return
        }

        let maxBytes = isText ? Self.maxTextPreviewBytes : 16 * 1024 * 1024
        if !isText && entryItem.sizeBytes > Int64(maxBytes) {
            innerPreview = .tooLarge(entryItem.sizeBytes)
            return
        }

        let darkSnap = isDark
        innerPreview = .loading
        previewTask = Task.detached(priority: .utility) {
            let extracted: Data? = {
                if let reader {
                    return try? reader.extract(named: entryPath, maxBytes: maxBytes)
                }
                if let url,
                   !ICloudPlatformService.isDataless(path: url.path),
                   let fresh = try? ZipArchiveReader(url: url),
                   let data = try? fresh.extract(named: entryPath, maxBytes: maxBytes)
                {
                    return data
                }
                return nil
            }()

            guard let data = extracted else {
                if !Task.isCancelled {
                    await MainActor.run {
                        self.innerPreview = entryItem.sizeBytes > Int64(maxBytes)
                            ? .tooLarge(entryItem.sizeBytes)
                            : .binaryFallback
                    }
                }
                return
            }

            let nextPreview: InnerPreview
            if isSVG {
                if let safe = SVGSanitizer.sanitize(data),
                   let cg = MediaImageDecoder.rasterizeSVG(data: safe, targetPixelSize: 640)
                {
                    nextPreview = .image(NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height)))
                } else {
                    nextPreview = .svgRejected
                }
            } else if isPDF {
                if let doc = PDFDocument(data: data), let page = doc.page(at: 0) {
                    let crop = page.bounds(for: .cropBox)
                    let box = (crop.width > 1 && crop.height > 1) ? crop : page.bounds(for: .mediaBox)
                    let rot = ((page.rotation % 360) + 360) % 360
                    let disp = (rot == 90 || rot == 270) ? CGSize(width: box.height, height: box.width) : box.size
                    let scale = min(2.0, 640.0 / max(1, max(disp.width, disp.height)))
                    let w = max(64, Int((disp.width * scale).rounded()))
                    let h = max(64, Int((disp.height * scale).rounded()))
                    let p3 = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
                    let info = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
                    if let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: p3, bitmapInfo: info) {
                        ctx.setFillColor(CGColor(colorSpace: p3, components: [1, 1, 1, 1])!)
                        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
                        ctx.scaleBy(x: scale, y: scale)
                        let targetBox: PDFDisplayBox = (crop.width > 1 && crop.height > 1) ? .cropBox : .mediaBox
                        ctx.concatenate(page.transform(for: targetBox))
                        page.draw(with: targetBox, to: ctx)
                        if let cg = ctx.makeImage() {
                            nextPreview = .pdfPage(
                                image: NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height)),
                                pageCount: doc.pageCount
                            )
                        } else {
                            nextPreview = .binaryFallback
                        }
                    } else {
                        nextPreview = .binaryFallback
                    }
                } else {
                    nextPreview = .binaryFallback
                }
            } else if isImage {
                if let src = CGImageSourceCreateWithData(data as CFData, nil) {
                    let opts: [CFString: Any] = [
                        kCGImageSourceCreateThumbnailFromImageAlways: true,
                        kCGImageSourceCreateThumbnailWithTransform: true,
                        kCGImageSourceThumbnailMaxPixelSize: 800,
                    ]
                    if let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
                        ?? CGImageSourceCreateImageAtIndex(src, 0, nil)
                    {
                        nextPreview = .image(NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height)))
                    } else {
                        nextPreview = .binaryFallback
                    }
                } else {
                    nextPreview = .binaryFallback
                }
            } else {
                // Bounded UTF-8 / Latin1 text/code preview with stateful syntax highlighting
                let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) ?? ""
                let lang = CodeLanguage.detect(ext: ext, hint: nil)
                let split = text.components(separatedBy: .newlines)
                let capped = Array(split.prefix(240))
                let hl = CodeSyntaxHighlighter.highlightLines(capped, language: lang, isDark: darkSnap)
                let truncated = (entryItem.sizeBytes > Int64(Self.maxTextPreviewBytes)) || (split.count > 240)
                nextPreview = .textCode(lines: hl, truncated: truncated, langName: lang.displayName)
            }

            guard !Task.isCancelled else { return }
            await MainActor.run {
                self.innerPreview = nextPreview
            }
        }
    }

    private func extractEntryToExternalDirectory(_ entry: ArchiveEntryItem) {
        guard let lib = appState.libHandle, !context.itemId.isEmpty else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.title = TroveL10n.t("archive.extract_panel_title", fallback: "选择提取目标目录（必须位于库外）")
        panel.prompt = TroveL10n.t("archive.extract_panel_prompt", fallback: "提取到此目录")

        let libPath = appState.libraryPath
        let itemId = context.itemId

        panel.begin { resp in
            guard resp == .OK, let destURL = panel.url else { return }
            if !libPath.isEmpty && ImportPipelineController.isSameOrInsideLibrary(destURL, libraryPath: libPath) {
                onToast?(TroveL10n.t("archive.extract_inside_guard", fallback: "安全护栏：禁止提取至资源库内部目录，请选择库外文件夹"), .warning)
                return
            }

            isExtracting = true
            Task.detached(priority: .userInitiated) {
                let res = lib.runAction(
                    name: "archive.extract_entry",
                    params: [
                        "id": itemId,
                        "entry_path": entry.path,
                        "dest_dir": destURL.path,
                    ],
                    dryRun: false,
                    journalDir: nil
                )
                let ok = (res?["status"] as? String) == "success" || res?["extractedPath"] != nil || res?["extracted_path"] != nil
                let msg = (res?["message"] as? String) ?? TroveLibraryHandle.lastError()?.displayText
                await MainActor.run {
                    self.isExtracting = false
                    if ok {
                        self.onToast?(
                            TroveL10n.f("archive.extract_ok", fallback: "已安全提取「%@」至 %@", entry.fileName, destURL.lastPathComponent),
                            .success
                        )
                    } else {
                        self.onToast?(msg ?? TroveL10n.t("archive.extract_failed", fallback: "提取归档条目失败"), .warning)
                    }
                }
            }
        }
    }

    /// Safely extracts the entire archive (`folderPrefix == nil`) or a single subfolder (`folderPrefix != nil`)
    /// into a user-chosen external directory, enforcing zip-slip, symlink, and library-boundary fail-closed guards.
    private func extractScopeToExternalDirectory(folderPrefix: String?, scopeLabel: String) {
        guard let reader = cachedReader else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.title = TroveL10n.f("archive.extract_scope_panel_title", fallback: "选择「%@」的库外提取目标目录", scopeLabel)
        panel.prompt = TroveL10n.t("archive.extract_panel_prompt", fallback: "提取到此目录")

        let libPath = appState.libraryPath
        let cleanLabel = scopeLabel
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "\\", with: "_")
            .replacingOccurrences(of: ":", with: "_")
            .replacingOccurrences(of: "\0", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let isUnsafeName = cleanLabel.isEmpty
            || cleanLabel == "."
            || cleanLabel == ".."
            || cleanLabel.allSatisfy({ $0 == "." })
        let folderName = isUnsafeName ? "Extracted" : cleanLabel

        panel.begin { resp in
            guard resp == .OK, let destParent = panel.url else { return }
            if !libPath.isEmpty && ImportPipelineController.isSameOrInsideLibrary(destParent, libraryPath: libPath) {
                onToast?(TroveL10n.t("archive.extract_inside_guard", fallback: "安全护栏：禁止提取至资源库内部目录，请选择库外文件夹"), .warning)
                return
            }

            isExtracting = true
            Task.detached(priority: .userInitiated) {
                let fm = FileManager.default
                let canonicalParent = destParent.resolvingSymlinksInPath().standardizedFileURL
                let targetRoot = canonicalParent.appendingPathComponent(folderName, isDirectory: true).standardizedFileURL
                guard targetRoot.path.hasPrefix(canonicalParent.path + "/") else {
                    await MainActor.run {
                        self.isExtracting = false
                        self.onToast?(TroveL10n.t("archive.extract_inside_guard", fallback: "安全护栏：无效的目标提取目录名"), .warning)
                    }
                    return
                }
                do {
                    try fm.createDirectory(at: targetRoot, withIntermediateDirectories: true)
                } catch {
                    let errMsg = error.localizedDescription
                    await MainActor.run {
                        self.isExtracting = false
                        self.onToast?(TroveL10n.f("archive.extract_failed_detail", fallback: "创建提取目录失败：%@", errMsg), .error)
                    }
                    return
                }

                let canonicalRoot = targetRoot.resolvingSymlinksInPath().standardizedFileURL.path
                let normalizedPrefix: String? = folderPrefix.map {
                    let t = $0.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                    return t.isEmpty ? "" : "\(t)/"
                }

                var extractedCount = 0
                var skippedCount = 0
                var totalBytesWritten: Int64 = 0
                let maxFileBytes = 64 * 1024 * 1024
                let maxTotalBytes: Int64 = 1024 * 1024 * 1024
                let maxFiles = 10_000

                for entry in reader.entries {
                    if extractedCount >= maxFiles { skippedCount += 1; continue }
                    if entry.isDir { continue }
                    let cleanPath = entry.name.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                    if cleanPath.isEmpty { continue }

                    let relSubpath: String
                    if let pfx = normalizedPrefix, !pfx.isEmpty {
                        guard cleanPath.hasPrefix(pfx) else { continue }
                        relSubpath = String(cleanPath.dropFirst(pfx.count))
                    } else {
                        relSubpath = cleanPath
                    }
                    guard !relSubpath.isEmpty else { continue }

                    // Fail-closed zip-slip, symlink & encryption checks
                    if entry.isSymlink || entry.isEncrypted || relSubpath.hasPrefix("/") || relSubpath.contains("\\") || relSubpath.contains("\0") {
                        skippedCount += 1
                        continue
                    }
                    let segments = relSubpath.split(separator: "/")
                    if segments.isEmpty || segments.contains("..") || segments.contains(".") {
                        skippedCount += 1
                        continue
                    }
                    let expectedSize = Int64(min(entry.uncompressedSize, UInt64(Int64.max)))
                    if expectedSize > Int64(maxFileBytes) || totalBytesWritten + expectedSize > maxTotalBytes {
                        skippedCount += 1
                        continue
                    }

                    let outURL = targetRoot.appendingPathComponent(relSubpath, isDirectory: false)
                    let outParent = outURL.deletingLastPathComponent()
                    do {
                        try fm.createDirectory(at: outParent, withIntermediateDirectories: true)
                        let resolvedParent = outParent.resolvingSymlinksInPath().standardizedFileURL.path
                        guard resolvedParent == canonicalRoot || resolvedParent.hasPrefix(canonicalRoot + "/") else {
                            skippedCount += 1
                            continue
                        }
                        let data = try reader.extract(entry, maxBytes: maxFileBytes)
                        try data.write(to: outURL, options: .atomic)
                        totalBytesWritten += Int64(data.count)
                        extractedCount += 1
                    } catch {
                        skippedCount += 1
                    }
                }

                let finalExtracted = extractedCount
                let finalSkipped = skippedCount
                await MainActor.run {
                    self.isExtracting = false
                    if finalExtracted > 0 {
                        NSWorkspace.shared.activateFileViewerSelecting([targetRoot])
                        if finalSkipped > 0 {
                            self.onToast?(
                                TroveL10n.f("archive.extract_batch_partial", fallback: "已提取 %d 个文件至「%@」（跳过 %d 项受限/加密条目）", finalExtracted, folderName, finalSkipped),
                                .success
                            )
                        } else {
                            self.onToast?(
                                TroveL10n.f("archive.extract_batch_ok", fallback: "已安全提取 %d 个文件至「%@」", finalExtracted, folderName),
                                .success
                            )
                        }
                    } else {
                        self.onToast?(TroveL10n.t("archive.extract_batch_empty", fallback: "未提取到可写入的安全条目（可能全部受加密、符号链接或体积限制拦截）"), .warning)
                    }
                }
            }
        }
    }

    private nonisolated static func parseEntriesWithMeta(from dict: [String: Any]) -> (entries: [ArchiveEntryItem], totalEntries: Int, truncated: Bool) {
        let container: [String: Any] = (dict["data"] as? [String: Any])
            ?? (dict["archive_entries"] as? [String: Any])
            ?? dict
        let rawList: [[String: Any]]? = (container["entries"] as? [[String: Any]])
            ?? (container["treeEntries"] as? [[String: Any]])
            ?? (container["items"] as? [[String: Any]])
            ?? (dict["entries"] as? [[String: Any]])
        guard let rawList else { return ([], 0, false) }
        let items: [ArchiveEntryItem] = rawList.compactMap { row in
            guard let path = (row["path"] as? String) ?? (row["name"] as? String), !path.isEmpty else {
                return nil
            }
            let size = ((row["size"] as? NSNumber) ?? (row["sizeBytes"] as? NSNumber) ?? (row["uncompressed_size"] as? NSNumber))?.int64Value ?? 0
            let comp = ((row["compressedSize"] as? NSNumber) ?? (row["compressed_size"] as? NSNumber))?.int64Value ?? 0
            let isDir = (row["isDir"] as? Bool) ?? (row["is_dir"] as? Bool) ?? path.hasSuffix("/")
            let isEnc = (row["isEncrypted"] as? Bool) ?? (row["is_encrypted"] as? Bool) ?? false
            let isSym = (row["isSymlink"] as? Bool) ?? (row["is_symlink"] as? Bool) ?? false
            return ArchiveEntryItem(path: path, sizeBytes: size, compressedBytes: comp, isDir: isDir, isEncrypted: isEnc, isSymlink: isSym)
        }
        let total = ((container["totalEntries"] as? NSNumber)
            ?? (container["total_entries"] as? NSNumber)
            ?? (container["entryCount"] as? NSNumber)
            ?? (container["fileCount"] as? NSNumber))?.intValue ?? items.count
        let trunc = (container["truncated"] as? Bool) ?? (total > items.count)
        return (items, total, trunc)
    }
}
