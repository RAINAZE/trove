import AppKit
import Foundation
import ImageIO
import SwiftUI

// MARK: - Prompt Template Variable Engine (Aligned with Rust CJK & {{var:default}} Parser)

enum PromptTemplateEngine {
    /// Supports Unicode letters/digits (including CJK), `_`, `-`, `.`, and optional `:default` value.
    private static let placeholderRegex = try? NSRegularExpression(
        pattern: #"\{\{\s*([\p{L}\p{N}_\-\.]+)(?:\s*:\s*([^}]+))?\s*\}\}"#
    )

    struct Slot: Identifiable, Equatable, Sendable {
        var id: String { name }
        let name: String
        let defaultValue: String
    }

    static func extractSlots(from template: String) -> [Slot] {
        guard !template.isEmpty, let re = placeholderRegex else { return [] }
        let ns = template as NSString
        let matches = re.matches(in: template, range: NSRange(location: 0, length: ns.length))
        var seen = Set<String>()
        var out: [Slot] = []
        for m in matches where m.numberOfRanges >= 2 {
            let name = ns.substring(with: m.range(at: 1))
            let defVal: String = (m.numberOfRanges >= 3 && m.range(at: 2).location != NSNotFound)
                ? ns.substring(with: m.range(at: 2)).trimmingCharacters(in: .whitespacesAndNewlines)
                : ""
            if seen.insert(name).inserted {
                out.append(Slot(name: name, defaultValue: defVal))
            }
        }
        return out
    }

    static func render(template: String, values: [String: String]) -> String {
        guard !template.isEmpty, let re = placeholderRegex else { return template }
        let ns = template as NSString
        let matches = re.matches(in: template, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return template }
        let result = NSMutableString(string: template)
        for m in matches.reversed() where m.numberOfRanges >= 2 {
            let name = ns.substring(with: m.range(at: 1))
            let defVal: String = (m.numberOfRanges >= 3 && m.range(at: 2).location != NSNotFound)
                ? ns.substring(with: m.range(at: 2)).trimmingCharacters(in: .whitespacesAndNewlines)
                : ""
            let custom = values[name]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let replacement = !custom.isEmpty ? custom : (!defVal.isEmpty ? defVal : ns.substring(with: m.range))
            result.replaceCharacters(in: m.range, with: replacement)
        }
        return result as String
    }
}

// MARK: - Native Markdown Block Renderer & Token Estimator

private enum PromptMarkdownBlock: Identifiable, Equatable {
    case heading(id: Int, level: Int, text: String)
    case paragraph(id: Int, text: String)
    case bulletItem(id: Int, text: String)
    case numberedItem(id: Int, number: String, text: String)
    case blockquote(id: Int, text: String)
    case codeBlock(id: Int, language: String, code: String)
    case horizontalRule(id: Int)

    var id: Int {
        switch self {
        case .heading(let id, _, _),
             .paragraph(let id, _),
             .bulletItem(let id, _),
             .numberedItem(let id, _, _),
             .blockquote(let id, _),
             .codeBlock(let id, _, _),
             .horizontalRule(let id):
            return id
        }
    }
}

private enum PromptMarkdownParser {
    static func parse(_ source: String) -> [PromptMarkdownBlock] {
        guard !source.isEmpty else { return [] }
        let lines = source.components(separatedBy: .newlines)
        var blocks: [PromptMarkdownBlock] = []
        var nextId = 0
        var i = 0

        func emitId() -> Int {
            defer { nextId += 1 }
            return nextId
        }

        while i < lines.count {
            let rawLine = lines[i]
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)

            if trimmed.isEmpty {
                i += 1
                continue
            }

            // Fenced code block ```lang
            if trimmed.hasPrefix("```") {
                let lang = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                var codeLines: [String] = []
                i += 1
                while i < lines.count {
                    if lines[i].trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                        i += 1
                        break
                    }
                    codeLines.append(lines[i])
                    i += 1
                }
                blocks.append(.codeBlock(id: emitId(), language: lang, code: codeLines.joined(separator: "\n")))
                continue
            }

            // Horizontal rule --- / *** / ___
            if isHorizontalRule(trimmed) {
                blocks.append(.horizontalRule(id: emitId()))
                i += 1
                continue
            }

            // Headings # .. ####
            if let (level, headingText) = parseHeading(trimmed) {
                blocks.append(.heading(id: emitId(), level: level, text: headingText))
                i += 1
                continue
            }

            // Blockquote >
            if trimmed.hasPrefix(">") {
                var quoteLines: [String] = []
                while i < lines.count {
                    let t = lines[i].trimmingCharacters(in: .whitespaces)
                    if t.hasPrefix(">") {
                        var body = String(t.dropFirst())
                        if body.hasPrefix(" ") { body.removeFirst() }
                        quoteLines.append(body)
                        i += 1
                    } else {
                        break
                    }
                }
                blocks.append(.blockquote(id: emitId(), text: quoteLines.joined(separator: "\n")))
                continue
            }

            // Bullet list item
            if let bulletBody = parseBullet(trimmed) {
                blocks.append(.bulletItem(id: emitId(), text: bulletBody))
                i += 1
                continue
            }

            // Numbered list item
            if let (num, numBody) = parseNumbered(trimmed) {
                blocks.append(.numberedItem(id: emitId(), number: num, text: numBody))
                i += 1
                continue
            }

            // Paragraph (merge consecutive plain lines)
            var paraLines: [String] = [rawLine]
            i += 1
            while i < lines.count {
                let nextRaw = lines[i]
                let nextTrim = nextRaw.trimmingCharacters(in: .whitespaces)
                if nextTrim.isEmpty
                    || nextTrim.hasPrefix("```")
                    || nextTrim.hasPrefix(">")
                    || isHorizontalRule(nextTrim)
                    || parseHeading(nextTrim) != nil
                    || parseBullet(nextTrim) != nil
                    || parseNumbered(nextTrim) != nil
                {
                    break
                }
                paraLines.append(nextRaw)
                i += 1
            }
            blocks.append(.paragraph(id: emitId(), text: paraLines.joined(separator: "\n")))
        }
        return blocks
    }

    private static func isHorizontalRule(_ s: String) -> Bool {
        let stripped = s.replacingOccurrences(of: " ", with: "")
        guard stripped.count >= 3 else { return false }
        return stripped.allSatisfy { $0 == "-" }
            || stripped.allSatisfy { $0 == "*" }
            || stripped.allSatisfy { $0 == "_" }
    }

    private static func parseHeading(_ s: String) -> (Int, String)? {
        var hashes = 0
        for ch in s {
            if ch == "#" { hashes += 1 } else { break }
        }
        guard hashes >= 1 && hashes <= 4 else { return nil }
        let rest = s.dropFirst(hashes)
        guard rest.first == " " else { return nil }
        return (hashes, rest.trimmingCharacters(in: .whitespaces))
    }

    private static func parseBullet(_ s: String) -> String? {
        guard s.count >= 2 else { return nil }
        let first = s[s.startIndex]
        let second = s[s.index(after: s.startIndex)]
        guard (first == "-" || first == "*" || first == "+") && second == " " else { return nil }
        return String(s.dropFirst(2))
    }

    private static func parseNumbered(_ s: String) -> (String, String)? {
        var idx = s.startIndex
        while idx < s.endIndex && s[idx].isNumber {
            idx = s.index(after: idx)
        }
        guard idx > s.startIndex && idx < s.endIndex && s[idx] == "." else { return nil }
        let afterDot = s.index(after: idx)
        guard afterDot < s.endIndex && s[afterDot] == " " else { return nil }
        let number = String(s[s.startIndex..<idx])
        let body = String(s[s.index(after: afterDot)...])
        return (number, body)
    }

    static func inlineAttributed(_ text: String) -> AttributedString {
        let opts = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace,
            failurePolicy: .returnPartiallyParsedIfPossible
        )
        if let parsed = try? AttributedString(markdown: text, options: opts) {
            return parsed
        }
        return AttributedString(text)
    }

    static func textMetrics(_ text: String) -> (chars: Int, words: Int, estTokens: Int) {
        let chars = text.count
        var cjkCount = 0
        var nonCJKBuffer = ""
        for scalar in text.unicodeScalars {
            let v = scalar.value
            let isCJK = (0x4E00...0x9FFF).contains(v)
                || (0x3400...0x4DBF).contains(v)
                || (0x3040...0x30FF).contains(v)
                || (0xAC00...0xD7AF).contains(v)
            if isCJK {
                cjkCount += 1
                nonCJKBuffer.append(" ")
            } else {
                nonCJKBuffer.unicodeScalars.append(scalar)
            }
        }
        let latinWords = nonCJKBuffer.split { $0.isWhitespace || $0.isNewline }.count
        let totalWords = latinWords + cjkCount
        let estTokens = max(chars == 0 ? 0 : 1, Int(ceil(Double(latinWords) * 1.3 + Double(cjkCount) * 0.7)))
        return (chars, totalWords, estTokens)
    }
}

private struct PromptMarkdownView: View {
    let source: String
    let isDark: Bool
    let onCopyCode: (String) -> Void

    private var blocks: [PromptMarkdownBlock] {
        PromptMarkdownParser.parse(source)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(blocks) { block in
                switch block {
                case .heading(_, let level, let text):
                    Text(PromptMarkdownParser.inlineAttributed(text))
                        .font(headingFont(level))
                        .foregroundStyle(.primary)
                        .padding(.top, level == 1 ? 6 : 3)
                        .textSelection(.enabled)

                case .paragraph(_, let text):
                    Text(PromptMarkdownParser.inlineAttributed(text))
                        .font(.system(size: 14, weight: .regular))
                        .lineSpacing(5)
                        .foregroundStyle(.primary.opacity(0.92))
                        .textSelection(.enabled)

                case .bulletItem(_, let text):
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("•")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle(.mint)
                        Text(PromptMarkdownParser.inlineAttributed(text))
                            .font(.system(size: 14))
                            .lineSpacing(4)
                            .foregroundStyle(.primary.opacity(0.92))
                            .textSelection(.enabled)
                    }
                    .padding(.leading, 6)

                case .numberedItem(_, let num, let text):
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("\(num).")
                            .font(.system(size: 13, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.cyan)
                            .frame(minWidth: 20, alignment: .trailing)
                        Text(PromptMarkdownParser.inlineAttributed(text))
                            .font(.system(size: 14))
                            .lineSpacing(4)
                            .foregroundStyle(.primary.opacity(0.92))
                            .textSelection(.enabled)
                    }
                    .padding(.leading, 4)

                case .blockquote(_, let text):
                    HStack(alignment: .top, spacing: 10) {
                        RoundedRectangle(cornerRadius: 2, style: .continuous)
                            .fill(Color.accentColor.opacity(0.75))
                            .frame(width: 3)
                        Text(PromptMarkdownParser.inlineAttributed(text))
                            .font(.system(size: 13.5))
                            .italic()
                            .lineSpacing(4)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                    .padding(.vertical, 4)
                    .padding(.horizontal, 10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        (isDark ? Color.white.opacity(0.05) : Color.black.opacity(0.04)),
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                    )

                case .codeBlock(_, let lang, let code):
                    VStack(alignment: .leading, spacing: 0) {
                        HStack {
                            Text(lang.isEmpty ? "CODE" : lang.uppercased())
                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button {
                                onCopyCode(code)
                            } label: {
                                Label(TroveL10n.t("common.copy", fallback: "复制"), systemImage: "doc.on.doc")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(isDark ? Color.white.opacity(0.06) : Color.black.opacity(0.05))

                        ScrollView(.horizontal, showsIndicators: true) {
                            let codeLang = CodeLanguage.detect(ext: lang.lowercased(), hint: lang)
                            let lines = code.components(separatedBy: .newlines)
                            let highlighted = CodeSyntaxHighlighter.highlightLines(lines, language: codeLang, isDark: isDark)
                            VStack(alignment: .leading, spacing: 2) {
                                ForEach(Array(highlighted.enumerated()), id: \.offset) { _, attrLine in
                                    Text(attrLine)
                                        .font(.system(size: 12, design: .monospaced))
                                        .textSelection(.enabled)
                                }
                            }
                            .padding(10)
                        }
                    }
                    .background(
                        (isDark ? Color.black.opacity(0.42) : Color(nsColor: .textBackgroundColor)),
                        in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .strokeBorder(isDark ? Color.white.opacity(0.12) : Color.black.opacity(0.10), lineWidth: 0.7)
                    )

                case .horizontalRule:
                    Divider()
                        .padding(.vertical, 4)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func headingFont(_ level: Int) -> Font {
        switch level {
        case 1: return .system(size: 20, weight: .bold)
        case 2: return .system(size: 17, weight: .semibold)
        case 3: return .system(size: 15, weight: .semibold)
        default: return .system(size: 14, weight: .semibold)
        }
    }
}

// MARK: - Phase 4 D7 Typographic Prompt & Copywriting Inspection Stage

struct TypographicPromptStageView: View {
    @ObservedObject var appState: AppState
    let context: AssetStageContext
    let onCopyText: (String) -> Void

    @Environment(\.colorScheme) private var colorScheme

    private nonisolated static let maxDiskReadBytes = 512 * 1024

    private struct LinkedCardInfo: Identifiable {
        let id: String
        let link: AssetLinkRecord
        let targetId: String
        let targetIdx: UInt32?
        let title: String
        let thumbPath: String?
    }

    private struct PromptProvenanceMeta: Equatable {
        let hasC2PA: Bool
        let generator: String?
        let modelName: String?
        let seed: String?
        let negativePrompt: String?
        let isVideoGenerator: Bool
    }

    @ViewState private var loadedBody: String = ""
    @ViewState private var isBodyTruncated: Bool = false
    @ViewState private var cachedSlots: [PromptTemplateEngine.Slot] = []
    @ViewState private var variableDrafts: [String: String] = [:]
    @ViewState private var editDraft: String = ""
    @ViewState private var isEditing: Bool = false
    @ViewState private var showRawSource: Bool = false
    @ViewState private var linkedCards: [LinkedCardInfo] = []
    @ViewState private var linkedThumbnails: [String: NSImage] = [:]
    @ViewState private var provenance: PromptProvenanceMeta? = nil
    @ViewState private var loadTask: Task<Void, Never>? = nil
    @ViewState private var thumbTask: Task<Void, Never>? = nil

    private var isDark: Bool { colorScheme == .dark }

    private var cardBackground: Color {
        isDark ? Color(white: 0.11).opacity(0.96) : Color(nsColor: .windowBackgroundColor).opacity(0.98)
    }

    private var panelBackground: Color {
        isDark ? Color.black.opacity(0.34) : Color(nsColor: .textBackgroundColor)
    }

    private var subtleFill: Color {
        isDark ? Color.white.opacity(0.06) : Color.black.opacity(0.045)
    }

    private var chipFill: Color {
        isDark ? Color.white.opacity(0.11) : Color.black.opacity(0.065)
    }

    private var borderColor: Color {
        isDark ? Color.white.opacity(0.14) : Color.black.opacity(0.12)
    }

    private var renderedOutput: String {
        if cachedSlots.isEmpty { return loadedBody }
        return PromptTemplateEngine.render(template: loadedBody, values: variableDrafts)
    }

    private var activeMetricText: String {
        isEditing ? editDraft : renderedOutput
    }

    private var canEditVirtualPayload: Bool {
        context.representation == .virtual || context.payload != nil
    }

    var body: some View {
        let metrics = PromptMarkdownParser.textMetrics(activeMetricText)
        ScrollView(.vertical, showsIndicators: true) {
            VStack(alignment: .leading, spacing: 16) {
                headerRow

                if let prov = provenance, (prov.hasC2PA || prov.generator != nil || prov.modelName != nil || prov.seed != nil) {
                    provenanceBadgeStrip(prov)
                }

                if !appState.isWritable && canEditVirtualPayload {
                    HStack(spacing: 6) {
                        Image(systemName: "lock.fill")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                        Text(appState.readOnlyReasonMessage)
                            .font(.caption2)
                            .foregroundStyle(.orange)
                            .lineLimit(2)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Color.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }

                // 1. Live {{var:default}} Placeholder Fill-In Form
                if !cachedSlots.isEmpty && !isEditing {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Label(
                                TroveL10n.f("prompt.slots_header", fallback: "模板变量填空（%d 槽位）", cachedSlots.count),
                                systemImage: "curlybraces"
                            )
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.primary.opacity(0.85))
                            Spacer()
                            if !variableDrafts.isEmpty {
                                Button(TroveL10n.t("prompt.reset_vars", fallback: "重置变量")) {
                                    variableDrafts.removeAll()
                                }
                                .buttonStyle(.plain)
                                .font(.caption2)
                                .foregroundStyle(.cyan)
                            }
                        }

                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 180), spacing: 8)], spacing: 8) {
                            ForEach(cachedSlots) { slot in
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("{{\(slot.name)}}")
                                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(.mint)
                                    TextField(
                                        slot.defaultValue.isEmpty ? slot.name : slot.defaultValue,
                                        text: Binding(
                                            get: { variableDrafts[slot.name] ?? "" },
                                            set: { variableDrafts[slot.name] = $0 }
                                        )
                                    )
                                    .textFieldStyle(.plain)
                                    .font(.caption)
                                    .foregroundStyle(.primary)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 5)
                                    .background(panelBackground, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                                            .strokeBorder(borderColor, lineWidth: 0.7)
                                    )
                                }
                            }
                        }
                    }
                    .padding(12)
                    .background(subtleFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }

                // 2. Editor or Rendered Typography / Raw Source Preview
                if isEditing {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(TroveL10n.t("prompt.edit_shortcut_hint", fallback: "编辑模式 · ⌘S 保存 · Esc 取消"))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text(TroveL10n.f("prompt.metrics_summary", fallback: "%d 字符 · %d 词 · ~%d tokens", metrics.chars, metrics.words, metrics.estTokens))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        TextEditor(text: $editDraft)
                            .font(.system(.body, design: .monospaced))
                            .scrollContentBackground(.hidden)
                            .foregroundStyle(.primary)
                            .padding(12)
                            .frame(minHeight: 220, maxHeight: 360)
                            .background(panelBackground, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .strokeBorder(Color.accentColor.opacity(0.6), lineWidth: 1)
                            )
                    }
                } else {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            Text(cachedSlots.isEmpty
                                ? TroveL10n.t("prompt.body_label", fallback: "正文内容")
                                : TroveL10n.t("prompt.rendered_label", fallback: "实时渲染预览"))
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                            if isBodyTruncated {
                                Text(TroveL10n.t("prompt.truncated_badge", fallback: "· 已截断至前 512 KB"))
                                    .font(.caption2)
                                    .foregroundStyle(.orange)
                            }
                            Spacer()
                            Text(TroveL10n.f("prompt.metrics_summary", fallback: "%d 字符 · %d 词 · ~%d tokens", metrics.chars, metrics.words, metrics.estTokens))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)

                            Picker("", selection: $showRawSource) {
                                Text(TroveL10n.t("prompt.mode_rendered", fallback: "渲染")).tag(false)
                                Text(TroveL10n.t("prompt.mode_raw", fallback: "源码")).tag(true)
                            }
                            .troveTabPicker()
                            .labelsHidden()
                            .frame(width: 112)
                        }

                        Group {
                            if renderedOutput.isEmpty {
                                Text(TroveL10n.t("prompt.empty_body", fallback: "（空文案）"))
                                    .font(.system(size: 14))
                                    .foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            } else if showRawSource {
                                Text(renderedOutput)
                                    .font(.system(size: 13, design: .monospaced))
                                    .lineSpacing(4.5)
                                    .foregroundStyle(.primary.opacity(0.92))
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            } else {
                                PromptMarkdownView(
                                    source: renderedOutput,
                                    isDark: isDark,
                                    onCopyCode: { code in onCopyText(code) }
                                )
                            }
                        }
                        .padding(16)
                        .background(panelBackground, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(borderColor.opacity(0.75), lineWidth: 0.75)
                        )
                    }
                }

                // 2b. Optional Negative Prompt block if attached from AI generation metadata
                if let neg = provenance?.negativePrompt, !neg.isEmpty, !isEditing {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(TroveL10n.t("prompt.negative_label", fallback: "反向提示词 (Negative Prompt)"))
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.orange)
                            Spacer()
                            Button {
                                onCopyText(neg)
                            } label: {
                                Label(TroveL10n.t("common.copy", fallback: "复制"), systemImage: "doc.on.doc")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                        Text(neg)
                            .font(.caption)
                            .foregroundStyle(.primary.opacity(0.85))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(10)
                            .background(Color.orange.opacity(0.09), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    }
                }

                // 3. Bidirectional asset_links Cards (Async Off-Main Thumbnails!)
                if !linkedCards.isEmpty {
                    linkedAssetsSection
                }
            }
            .padding(22)
        }
        .frame(maxWidth: 880, maxHeight: 660)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(cardBackground)
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(borderColor, lineWidth: 1)
                )
        )
        .shadow(color: .black.opacity(isDark ? 0.45 : 0.18), radius: 28, y: 12)
        .onAppear { hydrate() }
        .troveOnChange(of: context.itemId) { _, _ in hydrate() }
        .troveOnChange(of: context.payload?.bodyText) { _, next in
            if !isEditing, let next, !next.isEmpty, next != loadedBody {
                setBody(next, truncated: false)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .troveLightboxEscapePressed)) { note in
            if isEditing {
                isEditing = false
                editDraft = loadedBody
                if let box = note.object as? LightboxEscapeConsumeBox {
                    box.consumed = true
                }
            }
        }
        .troveOnKeyPress(characters: CharacterSet(charactersIn: "sS")) { press in
            if press.modifiers.contains(.command) && isEditing {
                saveEdit()
                return .handled
            }
            return .ignored
        }
        .onDisappear {
            loadTask?.cancel()
            thumbTask?.cancel()
        }
    }

    private func saveEdit() {
        guard appState.isWritable else {
            appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
            return
        }
        guard appState.libHandle != nil else {
            appState.showToast(TroveL10n.t("virtual.toast.update_failed", fallback: "更新内联资产失败"), severity: .error)
            return
        }
        appState.updateVirtualAsset(id: context.itemId, bodyText: editDraft)
        setBody(editDraft, truncated: false)
        isEditing = false
    }

    private var headerRow: some View {
        HStack(spacing: 10) {
            Image(systemName: context.payload?.typedKind?.sfSymbol ?? "text.badge.star")
                .font(.title3.weight(.semibold))
                .foregroundStyle(.mint)

            VStack(alignment: .leading, spacing: 2) {
                Text(context.name.isEmpty ? TroveL10n.t("prompt.default_title", fallback: "Prompt / 文案卡片") : context.name)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(context.payload?.typedKind?.displayName ?? context.ext.uppercased())
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            if canEditVirtualPayload {
                Button {
                    if isEditing {
                        saveEdit()
                    } else {
                        editDraft = loadedBody
                        isEditing = true
                    }
                } label: {
                    Label(
                        isEditing ? TroveL10n.t("common.save", fallback: "保存") : TroveL10n.t("common.edit", fallback: "编辑"),
                        systemImage: isEditing ? "checkmark" : "pencil"
                    )
                    .font(.caption.weight(.medium))
                    .foregroundStyle(isEditing ? .white : (appState.isWritable ? .primary : .secondary))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(isEditing ? Color.green.opacity(0.82) : chipFill, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(!appState.isWritable)
                .help(appState.isWritable
                    ? TroveL10n.t("prompt.edit_help", fallback: "就地编辑 Prompt / 文案（⌘S 保存 · Esc 取消）")
                    : appState.readOnlyReasonMessage)

                if isEditing {
                    Button(TroveL10n.t("common.cancel", fallback: "取消")) {
                        isEditing = false
                        editDraft = loadedBody
                    }
                    .buttonStyle(.plain)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                }
            }

            Button {
                onCopyText(isEditing ? editDraft : renderedOutput)
            } label: {
                Label(TroveL10n.t("prompt.copy_rendered", fallback: "复制渲染结果"), systemImage: "doc.on.doc")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Color.accentColor, in: Capsule())
            }
            .buttonStyle(.plain)
        }
    }

    @ViewBuilder
    private func provenanceBadgeStrip(_ prov: PromptProvenanceMeta) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 7) {
                if prov.hasC2PA {
                    Label(TroveL10n.t("prompt.badge.c2pa", fallback: "C2PA 内容凭证"), systemImage: "checkmark.seal.fill")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.green)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(Color.green.opacity(0.16), in: Capsule())
                }
                if let gen = prov.generator, !gen.isEmpty {
                    Label(
                        prov.isVideoGenerator ? "AI Video · \(gen)" : gen,
                        systemImage: prov.isVideoGenerator ? "video.badge.waveform" : "sparkles"
                    )
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.purple)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(Color.purple.opacity(0.18), in: Capsule())
                }
                if let model = prov.modelName, !model.isEmpty {
                    Button {
                        onCopyText(model)
                    } label: {
                        Label(model, systemImage: "cpu")
                            .font(.caption2.monospaced())
                            .foregroundStyle(.cyan)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(Color.cyan.opacity(0.14), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .help(TroveL10n.t("prompt.copy_model", fallback: "点按复制模型名"))
                }
                if let seed = prov.seed, !seed.isEmpty {
                    Button {
                        onCopyText(seed)
                    } label: {
                        Label("Seed: \(seed)", systemImage: "die.face.5")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.mint)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(Color.mint.opacity(0.14), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .help(TroveL10n.t("prompt.copy_seed", fallback: "点按复制 Seed"))
                }
            }
        }
    }

    private var linkedAssetsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(
                TroveL10n.f("prompt.links_header", fallback: "双向关联资产（asset_links · %d）", linkedCards.count),
                systemImage: "link"
            )
            .font(.caption.weight(.semibold))
            .foregroundStyle(.primary.opacity(0.82))

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(linkedCards) { card in
                        Button {
                            if let idx = card.targetIdx {
                                appState.openLightbox(itemIdx: idx)
                            }
                        } label: {
                            HStack(spacing: 8) {
                                if let img = linkedThumbnails[card.targetId] {
                                    Image(nsImage: img)
                                        .resizable()
                                        .aspectRatio(contentMode: .fill)
                                        .frame(width: 38, height: 38)
                                        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                                } else {
                                    Image(systemName: "doc.text.magnifyingglass")
                                        .font(.callout)
                                        .foregroundStyle(.cyan)
                                        .frame(width: 38, height: 38)
                                        .background(chipFill, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                                }

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(card.title)
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Text(card.link.linkKind)
                                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(.cyan)
                                }
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, 6)
                            .background(subtleFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(borderColor, lineWidth: 0.7)
                            )
                        }
                        .buttonStyle(.plain)
                        .disabled(card.targetIdx == nil)
                    }
                }
            }
        }
        .padding(12)
        .background(subtleFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func setBody(_ text: String, truncated: Bool) {
        loadedBody = text
        isBodyTruncated = truncated
        cachedSlots = PromptTemplateEngine.extractSlots(from: text)
    }

    private func hydrate() {
        loadTask?.cancel()
        thumbTask?.cancel()
        isEditing = false
        variableDrafts = [:]
        linkedThumbnails = [:]

        let detail = appState.libHandle?.itemDetailDict(itemIdx: context.itemIdx)
        let parsedLinks = detail.map { TroveLibraryHandle.parseLinks(from: $0) } ?? []

        // Parse C2PA + AI / AI-Video prompt badges
        let hasC2PA = context.traits.contains(.hasC2PA)
            || ((detail?["hasC2pa"] as? Bool) ?? (detail?["has_c2pa"] as? Bool) ?? false)
        let aiDict = detail?["ai"] as? [String: Any]
        let gen = (aiDict?["generator"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let model = (aiDict?["modelName"] as? String ?? aiDict?["model_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let seed = (aiDict?["seed"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let neg = (aiDict?["negativePrompt"] as? String ?? aiDict?["negative_prompt"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let videoGenKeywords = ["sora", "kling", "runway", "veo", "pika", "luma", "wan", "hailuo", "minimax", "vidu"]
        let isVidGen = gen.map { g in videoGenKeywords.contains(where: { g.lowercased().contains($0) }) } ?? false
        if hasC2PA || (gen?.isEmpty == false) || (model?.isEmpty == false) || (seed?.isEmpty == false) {
            provenance = PromptProvenanceMeta(
                hasC2PA: hasC2PA,
                generator: gen?.isEmpty == false ? gen : nil,
                modelName: model?.isEmpty == false ? model : nil,
                seed: seed?.isEmpty == false ? seed : nil,
                negativePrompt: neg?.isEmpty == false ? neg : nil,
                isVideoGenerator: isVidGen
            )
        } else {
            provenance = nil
        }

        // Resolve linked cards metadata once & decode thumbnails strictly off MainActor!
        var cards: [LinkedCardInfo] = []
        var thumbJobs: [(targetId: String, path: String)] = []
        for link in parsedLinks {
            let targetId = (link.srcAssetId == context.itemId) ? link.dstAssetId : link.srcAssetId
            let targetIdx = appState.itemIndex(forItemId: targetId)
            let targetBrief = targetIdx.flatMap { appState.libHandle?.itemBrief(itemIdx: $0) }
            let targetThumb = targetIdx.flatMap { appState.libHandle?.thumbPath(itemIdx: $0) ?? appState.libHandle?.originalPath(itemIdx: $0) }
            let title = targetBrief?.name ?? String(targetId.prefix(12))
            cards.append(LinkedCardInfo(
                id: link.id,
                link: link,
                targetId: targetId,
                targetIdx: targetIdx,
                title: title,
                thumbPath: targetThumb
            ))
            if let p = targetThumb, !p.isEmpty {
                thumbJobs.append((targetId, p))
            }
        }
        linkedCards = cards

        if !thumbJobs.isEmpty {
            let jobs = thumbJobs
            thumbTask = Task.detached(priority: .utility) {
                for job in jobs {
                    if Task.isCancelled { break }
                    if ICloudPlatformService.isDataless(path: job.path) { continue }
                    let url = URL(fileURLWithPath: job.path)
                    guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { continue }
                    let opts: [CFString: Any] = [
                        kCGImageSourceCreateThumbnailFromImageAlways: true,
                        kCGImageSourceCreateThumbnailWithTransform: true,
                        kCGImageSourceThumbnailMaxPixelSize: 96,
                    ]
                    guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { continue }
                    let img = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
                    guard !Task.isCancelled else { break }
                    await MainActor.run {
                        self.linkedThumbnails[job.targetId] = img
                    }
                }
            }
        }

        if let payloadBody = context.payload?.bodyText, !payloadBody.isEmpty {
            setBody(payloadBody, truncated: false)
            return
        }
        guard let path = context.originalPath, !path.isEmpty else {
            let fallback = (aiDict?["prompt"] as? String) ?? context.payload?.previewText ?? ""
            setBody(fallback, truncated: false)
            return
        }
        if ICloudPlatformService.isDataless(path: path) {
            setBody(TroveL10n.t("prompt.cloud_dataless", fallback: "该文本文件位于 iCloud 云端，下载后可查看内容"), truncated: false)
            return
        }
        loadTask = Task.detached(priority: .userInitiated) {
            var text = ""
            var truncated = false
            if let fh = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path)) {
                defer { try? fh.close() }
                let totalSize = (try? fh.seekToEnd()) ?? 0
                try? fh.seek(toOffset: 0)
                if let data = try? fh.read(upToCount: Self.maxDiskReadBytes) {
                    text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) ?? ""
                    truncated = totalSize > UInt64(Self.maxDiskReadBytes)
                }
            }
            guard !Task.isCancelled else { return }
            let finalText = text
            let finalTrunc = truncated
            await MainActor.run {
                self.setBody(finalText, truncated: finalTrunc)
            }
        }
    }
}
