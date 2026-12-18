import AppKit
import SwiftUI

// MARK: - P0-3 Disk Web Bookmark (.webloc / .url) Native Preview Card

struct LightboxWebBookmarkCardView: View {
    let title: String
    let filePath: String
    let onCopyText: (String) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @ViewState private var resolvedURLString: String? = nil
    @ViewState private var isLoading: Bool = true
    @ViewState private var parseError: String? = nil

    private var parsedURL: URL? {
        guard let raw = resolvedURLString?.trimmingCharacters(in: .whitespacesAndNewlines),
              let url = URL(string: raw),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https"
        else { return nil }
        return url
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(systemName: "link.circle.fill")
                    .font(.system(size: 30))
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title.isEmpty ? URL(fileURLWithPath: filePath).deletingPathExtension().lastPathComponent : title)
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                    if let host = parsedURL?.host, !host.isEmpty {
                        Text(host)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    } else {
                        Text(URL(fileURLWithPath: filePath).pathExtension.uppercased())
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
            }

            Divider().overlay(TroveGlassTokens.stageDivider)

            if isLoading {
                ProgressView()
                    .controlSize(.regular)
                    .frame(maxWidth: .infinity, minHeight: 80)
            } else if let raw = resolvedURLString, !raw.isEmpty {
                VStack(alignment: .leading, spacing: 12) {
                    Text(raw)
                        .font(.system(.callout, design: .monospaced))
                        .foregroundStyle(Color.accentColor)
                        .textSelection(.enabled)
                        .lineLimit(5)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            colorScheme == .dark ? Color.black.opacity(0.28) : Color.primary.opacity(0.05),
                            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                        )

                    HStack(spacing: 10) {
                        if let url = parsedURL {
                            Button {
                                NSWorkspace.shared.open(url)
                            } label: {
                                Label(TroveL10n.t("stage.action.open_link", fallback: "在浏览器打开"), systemImage: "safari")
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.regular)
                        }

                        Button {
                            onCopyText(raw)
                        } label: {
                            Label(TroveL10n.t("stage.bookmark.copy_url", fallback: "复制链接"), systemImage: "doc.on.doc")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.regular)

                        Button {
                            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: filePath)])
                        } label: {
                            Label(TroveL10n.t("video.outbound.reveal_finder", fallback: "在 Finder 中显示"), systemImage: "folder")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.regular)
                    }
                }
            } else {
                Text(parseError ?? TroveL10n.t("stage.bookmark.unreadable", fallback: "未能从书签文件中解析出有效的 HTTP/HTTPS 链接。"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(24)
        .frame(maxWidth: 620)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color(nsColor: .windowBackgroundColor).opacity(colorScheme == .dark ? 0.92 : 0.96))
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(TroveGlassTokens.darkStageBorder, lineWidth: 1)
                )
        )
        .shadow(color: .black.opacity(colorScheme == .dark ? 0.45 : 0.14), radius: 24, y: 10)
        .onAppear { loadBookmarkURL() }
        .troveOnChange(of: filePath) { _, _ in loadBookmarkURL() }
    }

    private func loadBookmarkURL() {
        let path = filePath
        isLoading = true
        parseError = nil
        resolvedURLString = nil
        Task.detached(priority: .userInitiated) {
            let parsed = Self.parseBookmarkFile(path: path)
            await MainActor.run {
                self.resolvedURLString = parsed
                self.isLoading = false
                if parsed == nil {
                    self.parseError = TroveL10n.t("stage.bookmark.unreadable", fallback: "未能从书签文件中解析出有效的 HTTP/HTTPS 链接。")
                }
            }
        }
    }

    private nonisolated static func parseBookmarkFile(path: String) -> String? {
        guard !ICloudPlatformService.isDataless(path: path),
              let data = try? Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe),
              data.count <= 256 * 1024
        else { return nil }

        // 1. macOS .webloc (XML or binary property list with `"URL"` key)
        if let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
           let urlStr = plist["URL"] as? String
        {
            let trimmed = urlStr.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }

        // 2. Windows / cross-platform .url INI format (`URL=https://...`)
        if let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) {
            for rawLine in text.split(whereSeparator: \.isNewline) {
                let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                if line.lowercased().hasPrefix("url=") {
                    let val = String(line.dropFirst(4)).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !val.isEmpty { return val }
                }
            }
        }
        return nil
    }
}
