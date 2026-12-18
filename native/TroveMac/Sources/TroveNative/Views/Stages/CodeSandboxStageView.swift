import AppKit
import Foundation
import SwiftUI

// MARK: - Stateful Multi-Language Pure-Swift Lexical Highlighter

enum CodeLanguage: String, CaseIterable, Sendable {
    case swift, rust, javascript, typescript, jsx, tsx, css, html, json, python
    case glsl, metal, wgsl, hlsl, shell
    case yaml, toml, sql, c, cpp, go, java, kotlin, ruby, php, lua, zig, markdown
    case plain

    static func detect(ext: String, hint: String?) -> CodeLanguage {
        let key = (hint?.isEmpty == false ? hint! : ext)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
        switch key {
        case "swift": return .swift
        case "rs", "rust": return .rust
        case "js", "mjs", "cjs", "javascript": return .javascript
        case "jsx": return .jsx
        case "ts", "mts", "cts", "typescript": return .typescript
        case "tsx": return .tsx
        case "css", "scss", "less": return .css
        case "html", "htm", "svg", "xml", "xhtml", "plist": return .html
        case "json", "jsonc", "jsonl": return .json
        case "py", "pyi", "python": return .python
        case "glsl", "frag", "vert", "fsh", "vsh": return .glsl
        case "metal", "msl": return .metal
        case "wgsl": return .wgsl
        case "hlsl", "fx": return .hlsl
        case "sh", "zsh", "bash", "fish", "shell": return .shell
        case "yaml", "yml": return .yaml
        case "toml": return .toml
        case "sql": return .sql
        case "c", "h": return .c
        case "cpp", "cc", "cxx", "hpp", "hh", "hxx", "mm", "m": return .cpp
        case "go", "golang": return .go
        case "java": return .java
        case "kt", "kts", "kotlin": return .kotlin
        case "rb", "ruby": return .ruby
        case "php": return .php
        case "lua": return .lua
        case "zig": return .zig
        case "md", "markdown", "mdx": return .markdown
        default: return .plain
        }
    }

    var displayName: String {
        switch self {
        case .swift: return "Swift"
        case .rust: return "Rust"
        case .javascript: return "JavaScript"
        case .jsx: return "JSX"
        case .typescript: return "TypeScript"
        case .tsx: return "TSX"
        case .css: return "CSS / SCSS"
        case .html: return "HTML / XML"
        case .json: return "JSON"
        case .python: return "Python"
        case .glsl: return "GLSL"
        case .metal: return "Metal MSL"
        case .wgsl: return "WGSL"
        case .hlsl: return "HLSL"
        case .shell: return "Shell"
        case .yaml: return "YAML"
        case .toml: return "TOML"
        case .sql: return "SQL"
        case .c: return "C"
        case .cpp: return "C++"
        case .go: return "Go"
        case .java: return "Java"
        case .kotlin: return "Kotlin"
        case .ruby: return "Ruby"
        case .php: return "PHP"
        case .lua: return "Lua"
        case .zig: return "Zig"
        case .markdown: return "Markdown"
        case .plain: return "Code"
        }
    }

    var supportsCBlockComments: Bool {
        switch self {
        case .swift, .rust, .javascript, .jsx, .typescript, .tsx, .css, .glsl, .metal, .wgsl, .hlsl, .sql, .c, .cpp, .go, .java, .kotlin, .php:
            return true
        default:
            return false
        }
    }

    var supportsSlashLineComments: Bool {
        switch self {
        case .swift, .rust, .javascript, .jsx, .typescript, .tsx, .glsl, .metal, .wgsl, .hlsl, .c, .cpp, .go, .java, .kotlin, .php, .zig:
            return true
        default:
            return false
        }
    }

    var supportsHashComments: Bool {
        switch self {
        case .python, .shell, .yaml, .toml, .ruby, .php:
            return true
        default:
            return false
        }
    }

    var supportsDashLineComments: Bool {
        self == .sql || self == .lua
    }
}

enum CodeSyntaxHighlighter {
    enum LexerState: Equatable, Sendable {
        case normal
        case blockComment        // /* ... */
        case htmlComment         // <!-- ... -->
        case tripleDoubleQuote   // """ ... """
        case tripleSingleQuote   // ''' ... '''
        case backtickTemplate    // ` ... `
    }

    private static let kwByLang: [CodeLanguage: Set<String>] = [
        .swift: ["import", "struct", "class", "enum", "protocol", "extension", "func", "let", "var", "if", "else", "guard", "switch", "case", "default", "for", "while", "repeat", "return", "async", "await", "throws", "rethrows", "try", "catch", "private", "fileprivate", "internal", "public", "open", "static", "final", "override", "mutating", "nonisolated", "actor", "true", "false", "nil", "self", "Self", "some", "any", "in", "where", "as", "is", "defer", "init", "deinit"],
        .rust: ["use", "mod", "pub", "fn", "let", "mut", "const", "static", "struct", "enum", "impl", "trait", "for", "in", "while", "loop", "if", "else", "match", "return", "break", "continue", "async", "await", "unsafe", "extern", "where", "type", "as", "ref", "move", "true", "false", "Self", "self", "Some", "None", "Ok", "Err"],
        .javascript: ["import", "export", "default", "from", "const", "let", "var", "function", "return", "if", "else", "for", "of", "in", "while", "do", "switch", "case", "break", "continue", "async", "await", "try", "catch", "finally", "throw", "new", "class", "extends", "super", "this", "typeof", "instanceof", "true", "false", "null", "undefined"],
        .jsx: ["import", "export", "default", "from", "const", "let", "var", "function", "return", "if", "else", "for", "of", "in", "while", "switch", "case", "break", "async", "await", "try", "catch", "new", "class", "extends", "this", "true", "false", "null", "undefined"],
        .typescript: ["import", "export", "default", "from", "const", "let", "var", "function", "return", "if", "else", "for", "of", "in", "while", "switch", "case", "break", "async", "await", "try", "catch", "new", "class", "extends", "implements", "interface", "type", "enum", "readonly", "public", "private", "protected", "keyof", "infer", "as", "satisfies", "true", "false", "null", "undefined"],
        .tsx: ["import", "export", "default", "from", "const", "let", "var", "function", "return", "if", "else", "for", "of", "in", "while", "switch", "case", "break", "async", "await", "try", "catch", "new", "class", "extends", "implements", "interface", "type", "enum", "readonly", "public", "private", "as", "true", "false", "null", "undefined"],
        .python: ["import", "from", "as", "def", "class", "return", "if", "elif", "else", "for", "in", "while", "with", "try", "except", "finally", "raise", "async", "await", "lambda", "yield", "pass", "break", "continue", "global", "nonlocal", "True", "False", "None", "and", "or", "not", "is"],
        .glsl: ["void", "float", "double", "int", "uint", "bool", "vec2", "vec3", "vec4", "ivec2", "ivec3", "ivec4", "uvec2", "uvec3", "uvec4", "mat2", "mat3", "mat4", "uniform", "layout", "in", "out", "inout", "const", "struct", "if", "else", "for", "while", "do", "return", "break", "continue", "discard", "sampler2D", "precision", "highp", "mediump", "lowp"],
        .metal: ["vertex", "fragment", "kernel", "struct", "constant", "device", "thread", "threadgroup", "using", "namespace", "metal", "float", "float2", "float3", "float4", "float2x2", "float3x3", "float4x4", "half", "half2", "half3", "half4", "int", "uint", "bool", "void", "texture2d", "texture3d", "sampler", "return", "if", "else", "for", "while", "do", "break", "continue", "const", "static", "inline"],
        .wgsl: ["fn", "let", "var", "const", "override", "struct", "alias", "if", "else", "for", "while", "loop", "switch", "case", "default", "return", "break", "continue", "discard", "f32", "f16", "i32", "u32", "bool", "vec2", "vec3", "vec4", "mat2x2", "mat3x3", "mat4x4", "texture_2d", "sampler", "uniform", "storage", "workgroup", "private", "function", "true", "false"],
        .hlsl: ["float", "float2", "float3", "float4", "float3x3", "float4x4", "half", "int", "uint", "bool", "void", "struct", "cbuffer", "tbuffer", "Texture2D", "SamplerState", "static", "const", "uniform", "in", "out", "inout", "if", "else", "for", "while", "do", "return", "break", "continue", "discard", "register", "packoffset"],
        .shell: ["if", "then", "else", "elif", "fi", "for", "in", "do", "done", "while", "until", "case", "esac", "export", "local", "readonly", "function", "return", "exit", "echo", "printf", "set", "unset", "true", "false"],
        .css: ["display", "position", "color", "background", "background-color", "margin", "padding", "border", "border-radius", "flex", "grid", "font", "font-size", "font-weight", "width", "height", "opacity", "transform", "transition", "animation", "var", "calc", "clamp", "min", "max", "important"],
        .html: ["html", "head", "body", "div", "span", "section", "header", "footer", "main", "style", "script", "svg", "path", "rect", "circle", "defs", "linearGradient", "stop", "class", "id", "viewBox", "fill", "stroke"],
        .json: ["true", "false", "null"],
        .yaml: ["true", "false", "null", "yes", "no", "on", "off"],
        .toml: ["true", "false"],
        .sql: ["SELECT", "FROM", "WHERE", "JOIN", "LEFT", "RIGHT", "INNER", "OUTER", "ON", "GROUP", "BY", "ORDER", "ASC", "DESC", "LIMIT", "OFFSET", "INSERT", "INTO", "VALUES", "UPDATE", "SET", "DELETE", "CREATE", "TABLE", "INDEX", "VIEW", "DROP", "ALTER", "ADD", "PRIMARY", "KEY", "FOREIGN", "REFERENCES", "NOT", "NULL", "AND", "OR", "IN", "AS", "DISTINCT", "CASE", "WHEN", "THEN", "ELSE", "END", "EXISTS", "UNION", "ALL", "select", "from", "where", "join", "left", "on", "group", "by", "order", "limit", "insert", "into", "values", "update", "set", "delete", "create", "table", "index", "and", "or", "not", "null", "as", "in"],
        .c: ["auto", "break", "case", "char", "const", "continue", "default", "do", "double", "else", "enum", "extern", "float", "for", "goto", "if", "inline", "int", "long", "register", "restrict", "return", "short", "signed", "sizeof", "static", "struct", "switch", "typedef", "union", "unsigned", "void", "volatile", "while", "NULL", "true", "false"],
        .cpp: ["alignas", "alignof", "auto", "bool", "break", "case", "catch", "char", "class", "const", "constexpr", "continue", "default", "delete", "do", "double", "else", "enum", "explicit", "extern", "false", "float", "for", "friend", "if", "inline", "int", "long", "mutable", "namespace", "new", "noexcept", "nullptr", "operator", "override", "private", "protected", "public", "return", "short", "signed", "sizeof", "static", "struct", "switch", "template", "this", "throw", "true", "try", "typedef", "typename", "union", "unsigned", "using", "virtual", "void", "volatile", "while"],
        .go: ["break", "case", "chan", "const", "continue", "default", "defer", "else", "fallthrough", "for", "func", "go", "goto", "if", "import", "interface", "map", "package", "range", "return", "select", "struct", "switch", "type", "var", "true", "false", "nil", "iota"],
        .java: ["abstract", "assert", "boolean", "break", "byte", "case", "catch", "char", "class", "continue", "default", "do", "double", "else", "enum", "extends", "final", "finally", "float", "for", "if", "implements", "import", "instanceof", "int", "interface", "long", "new", "package", "private", "protected", "public", "record", "return", "short", "static", "super", "switch", "synchronized", "this", "throw", "throws", "try", "var", "void", "while", "true", "false", "null"],
        .kotlin: ["abstract", "as", "break", "by", "catch", "class", "companion", "const", "constructor", "continue", "data", "do", "else", "enum", "false", "final", "finally", "for", "fun", "if", "import", "in", "init", "interface", "internal", "is", "lateinit", "null", "object", "open", "operator", "override", "package", "private", "protected", "public", "return", "sealed", "super", "suspend", "this", "throw", "true", "try", "typealias", "val", "var", "when", "while"],
        .ruby: ["BEGIN", "END", "alias", "and", "begin", "break", "case", "class", "def", "defined?", "do", "else", "elsif", "end", "ensure", "false", "for", "if", "in", "module", "next", "nil", "not", "or", "redo", "rescue", "retry", "return", "self", "super", "then", "true", "undef", "unless", "until", "when", "while", "yield", "require", "include"],
        .php: ["abstract", "and", "array", "as", "break", "callable", "case", "catch", "class", "clone", "const", "continue", "declare", "default", "do", "echo", "else", "elseif", "empty", "enddeclare", "endfor", "endforeach", "endif", "endswitch", "endwhile", "enum", "extends", "final", "finally", "fn", "for", "foreach", "function", "global", "if", "implements", "include", "instanceof", "interface", "isset", "match", "namespace", "new", "or", "private", "protected", "public", "readonly", "require", "return", "static", "switch", "throw", "trait", "try", "unset", "use", "var", "while", "yield", "true", "false", "null"],
        .lua: ["and", "break", "do", "else", "elseif", "end", "false", "for", "function", "goto", "if", "in", "local", "nil", "not", "or", "repeat", "return", "then", "true", "until", "while"],
        .zig: ["addrspace", "align", "allowzero", "and", "anyframe", "anytype", "asm", "async", "await", "break", "callconv", "catch", "comptime", "const", "continue", "defer", "else", "enum", "errdefer", "error", "export", "extern", "fn", "for", "if", "inline", "noalias", "nosuspend", "or", "orelse", "packed", "pub", "resume", "return", "struct", "suspend", "switch", "test", "threadlocal", "try", "union", "unreachable", "var", "volatile", "while", "true", "false", "null", "undefined"],
    ]

    private struct Palette {
        let comment: Color
        let string: Color
        let key: Color
        let number: Color
        let keyword: Color
        let attr: Color
        let type: Color
        let tag: Color
        let heading: Color
        let ident: Color
        let punct: Color

        let nsComment: NSColor
        let nsString: NSColor
        let nsKey: NSColor
        let nsNumber: NSColor
        let nsKeyword: NSColor
        let nsAttr: NSColor
        let nsType: NSColor
        let nsTag: NSColor
        let nsHeading: NSColor
        let nsIdent: NSColor
        let nsPunct: NSColor
    }

    private static let darkPalette = Palette(
        comment: Color(red: 0.48, green: 0.55, blue: 0.62),
        string:  Color(red: 0.99, green: 0.56, blue: 0.44),
        key:     Color(red: 0.52, green: 0.84, blue: 0.98),
        number:  Color(red: 0.84, green: 0.77, blue: 0.44),
        keyword: Color(red: 0.96, green: 0.48, blue: 0.74),
        attr:    Color(red: 0.96, green: 0.58, blue: 0.80),
        type:    Color(red: 0.48, green: 0.84, blue: 0.95),
        tag:     Color(red: 0.45, green: 0.78, blue: 0.99),
        heading: Color(red: 0.54, green: 0.82, blue: 1.00),
        ident:   Color.white.opacity(0.92),
        punct:   Color.white.opacity(0.68),
        nsComment: NSColor(srgbRed: 0.48, green: 0.55, blue: 0.62, alpha: 1.0),
        nsString:  NSColor(srgbRed: 0.99, green: 0.56, blue: 0.44, alpha: 1.0),
        nsKey:     NSColor(srgbRed: 0.52, green: 0.84, blue: 0.98, alpha: 1.0),
        nsNumber:  NSColor(srgbRed: 0.84, green: 0.77, blue: 0.44, alpha: 1.0),
        nsKeyword: NSColor(srgbRed: 0.96, green: 0.48, blue: 0.74, alpha: 1.0),
        nsAttr:    NSColor(srgbRed: 0.96, green: 0.58, blue: 0.80, alpha: 1.0),
        nsType:    NSColor(srgbRed: 0.48, green: 0.84, blue: 0.95, alpha: 1.0),
        nsTag:     NSColor(srgbRed: 0.45, green: 0.78, blue: 0.99, alpha: 1.0),
        nsHeading: NSColor(srgbRed: 0.54, green: 0.82, blue: 1.00, alpha: 1.0),
        nsIdent:   NSColor(white: 0.94, alpha: 1.0),
        nsPunct:   NSColor(white: 0.70, alpha: 1.0)
    )

    private static let lightPalette = Palette(
        comment: Color(red: 0.42, green: 0.47, blue: 0.53),
        string:  Color(red: 0.77, green: 0.16, blue: 0.10),
        key:     Color(red: 0.05, green: 0.40, blue: 0.68),
        number:  Color(red: 0.11, green: 0.00, blue: 0.81),
        keyword: Color(red: 0.62, green: 0.14, blue: 0.56),
        attr:    Color(red: 0.54, green: 0.24, blue: 0.12),
        type:    Color(red: 0.11, green: 0.46, blue: 0.56),
        tag:     Color(red: 0.08, green: 0.36, blue: 0.68),
        heading: Color(red: 0.08, green: 0.34, blue: 0.72),
        ident:   Color(white: 0.12),
        punct:   Color(white: 0.34),
        nsComment: NSColor(srgbRed: 0.42, green: 0.47, blue: 0.53, alpha: 1.0),
        nsString:  NSColor(srgbRed: 0.77, green: 0.16, blue: 0.10, alpha: 1.0),
        nsKey:     NSColor(srgbRed: 0.05, green: 0.40, blue: 0.68, alpha: 1.0),
        nsNumber:  NSColor(srgbRed: 0.11, green: 0.00, blue: 0.81, alpha: 1.0),
        nsKeyword: NSColor(srgbRed: 0.62, green: 0.14, blue: 0.56, alpha: 1.0),
        nsAttr:    NSColor(srgbRed: 0.54, green: 0.24, blue: 0.12, alpha: 1.0),
        nsType:    NSColor(srgbRed: 0.11, green: 0.46, blue: 0.56, alpha: 1.0),
        nsTag:     NSColor(srgbRed: 0.08, green: 0.36, blue: 0.68, alpha: 1.0),
        nsHeading: NSColor(srgbRed: 0.08, green: 0.34, blue: 0.72, alpha: 1.0),
        nsIdent:   NSColor(white: 0.12, alpha: 1.0),
        nsPunct:   NSColor(white: 0.34, alpha: 1.0)
    )

    private enum TokenRole {
        case comment, string, key, number, keyword, attr, type, tag, heading, ident, punct
    }

    private static func swiftColor(_ role: TokenRole, isDark: Bool) -> Color {
        let p = isDark ? darkPalette : lightPalette
        switch role {
        case .comment: return p.comment
        case .string: return p.string
        case .key: return p.key
        case .number: return p.number
        case .keyword: return p.keyword
        case .attr: return p.attr
        case .type: return p.type
        case .tag: return p.tag
        case .heading: return p.heading
        case .ident: return p.ident
        case .punct: return p.punct
        }
    }

    private static func nsColor(_ role: TokenRole, isDark: Bool) -> NSColor {
        let p = isDark ? darkPalette : lightPalette
        switch role {
        case .comment: return p.nsComment
        case .string: return p.nsString
        case .key: return p.nsKey
        case .number: return p.nsNumber
        case .keyword: return p.nsKeyword
        case .attr: return p.nsAttr
        case .type: return p.nsType
        case .tag: return p.nsTag
        case .heading: return p.nsHeading
        case .ident: return p.nsIdent
        case .punct: return p.nsPunct
        }
    }

    /// Stateless single-line compatibility entry point.
    static func highlight(line: String, language: CodeLanguage, isDark: Bool = true) -> AttributedString {
        var state: LexerState = .normal
        return highlight(line: line, language: language, state: &state, isDark: isDark)
    }

    /// Cross-line stateful highlighter intended to run once off-main on file load.
    static func highlightLines(_ lines: [String], language: CodeLanguage, isDark: Bool = true) -> [AttributedString] {
        var state: LexerState = .normal
        var out: [AttributedString] = []
        out.reserveCapacity(lines.count)
        for line in lines {
            out.append(highlight(line: line, language: language, state: &state, isDark: isDark))
        }
        return out
    }

    /// Builds a single syntax-highlighted `NSAttributedString` for native `NSTextView` drag-selection & `⌘C`.
    static func highlightNSAttributedString(
        lines: [String],
        language: CodeLanguage,
        isDark: Bool,
        fontSize: CGFloat = 12,
        matchLines: Set<Int> = [],
        activeHitLine: Int = -1
    ) -> NSAttributedString {
        let regularFont = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
        let boldFont = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .semibold)
        let para = NSMutableParagraphStyle()
        para.lineSpacing = 3.0

        let result = NSMutableAttributedString()
        var state: LexerState = .normal
        let activeBg = isDark ? NSColor.systemCyan.withAlphaComponent(0.24) : NSColor.systemBlue.withAlphaComponent(0.18)
        let matchBg = isDark ? NSColor.systemYellow.withAlphaComponent(0.16) : NSColor.systemYellow.withAlphaComponent(0.28)

        for (lineIdx, line) in lines.enumerated() {
            let lineStart = result.length
            let runs = tokenize(line: line, language: language, state: &state)
            if runs.isEmpty {
                result.append(NSAttributedString(string: "", attributes: [
                    .font: regularFont,
                    .foregroundColor: nsColor(.ident, isDark: isDark),
                    .paragraphStyle: para,
                ]))
            } else {
                for run in runs {
                    var attrs: [NSAttributedString.Key: Any] = [
                        .font: run.bold ? boldFont : regularFont,
                        .foregroundColor: nsColor(run.role, isDark: isDark),
                        .paragraphStyle: para,
                    ]
                    if lineIdx == activeHitLine {
                        attrs[.backgroundColor] = activeBg
                    } else if matchLines.contains(lineIdx) {
                        attrs[.backgroundColor] = matchBg
                    }
                    result.append(NSAttributedString(string: run.text, attributes: attrs))
                }
            }
            if lineIdx < lines.count - 1 {
                var nlAttrs: [NSAttributedString.Key: Any] = [
                    .font: regularFont,
                    .foregroundColor: nsColor(.ident, isDark: isDark),
                    .paragraphStyle: para,
                ]
                if lineIdx == activeHitLine {
                    nlAttrs[.backgroundColor] = activeBg
                } else if matchLines.contains(lineIdx) {
                    nlAttrs[.backgroundColor] = matchBg
                }
                result.append(NSAttributedString(string: "\n", attributes: nlAttrs))
            }
            if result.length == lineStart && (lineIdx == activeHitLine || matchLines.contains(lineIdx)) {
                // empty matched line already has newline styled above
            }
        }
        return result
    }

    static func highlight(line: String, language: CodeLanguage, state: inout LexerState, isDark: Bool = true) -> AttributedString {
        let runs = tokenize(line: line, language: language, state: &state)
        var result = AttributedString()
        for run in runs {
            guard !run.text.isEmpty else { continue }
            var part = AttributedString(run.text)
            part.foregroundColor = swiftColor(run.role, isDark: isDark)
            if run.bold {
                part.font = .system(size: 12, design: .monospaced).weight(.semibold)
            }
            result.append(part)
        }
        return result
    }

    private struct HighlightRun {
        let text: String
        let role: TokenRole
        let bold: Bool
    }

    private static func tokenize(line: String, language: CodeLanguage, state: inout LexerState) -> [HighlightRun] {
        if language == .markdown {
            return tokenizeMarkdownLine(line, state: &state)
        }
        var runs: [HighlightRun] = []
        let chars = Array(line)
        let n = chars.count
        let keywords = kwByLang[language] ?? []

        var i = 0
        func appendRun(_ s: String, role: TokenRole, bold: Bool = false) {
            guard !s.isEmpty else { return }
            runs.append(HighlightRun(text: s, role: role, bold: bold))
        }

        while i < n {
            // 1. Continue open multi-line states carried from previous lines
            switch state {
            case .blockComment:
                var j = i
                var closed = false
                while j < n {
                    if j + 1 < n && chars[j] == "*" && chars[j + 1] == "/" {
                        j += 2
                        closed = true
                        break
                    }
                    j += 1
                }
                appendRun(String(chars[i..<j]), role: .comment)
                if closed { state = .normal }
                i = j
                continue

            case .htmlComment:
                var j = i
                var closed = false
                while j < n {
                    if j + 2 < n && chars[j] == "-" && chars[j + 1] == "-" && chars[j + 2] == ">" {
                        j += 3
                        closed = true
                        break
                    }
                    j += 1
                }
                appendRun(String(chars[i..<j]), role: .comment)
                if closed { state = .normal }
                i = j
                continue

            case .tripleDoubleQuote, .tripleSingleQuote:
                let q: Character = (state == .tripleDoubleQuote) ? "\"" : "'"
                var j = i
                var closed = false
                while j < n {
                    if chars[j] == "\\" && j + 1 < n { j += 2; continue }
                    if j + 2 < n && chars[j] == q && chars[j + 1] == q && chars[j + 2] == q {
                        j += 3
                        closed = true
                        break
                    }
                    j += 1
                }
                appendRun(String(chars[i..<j]), role: .string)
                if closed { state = .normal }
                i = j
                continue

            case .backtickTemplate:
                var j = i
                var closed = false
                while j < n {
                    if chars[j] == "\\" && j + 1 < n { j += 2; continue }
                    if chars[j] == "`" {
                        j += 1
                        closed = true
                        break
                    }
                    j += 1
                }
                appendRun(String(chars[i..<j]), role: .string)
                if closed { state = .normal }
                i = j
                continue

            case .normal:
                break
            }

            let c = chars[i]

            // 2. HTML / XML multi-line comment `<!-- ... -->`
            if language == .html && i + 3 < n && chars[i] == "<" && chars[i + 1] == "!" && chars[i + 2] == "-" && chars[i + 3] == "-" {
                var j = i + 4
                var closed = false
                while j < n {
                    if j + 2 < n && chars[j] == "-" && chars[j + 1] == "-" && chars[j + 2] == ">" {
                        j += 3
                        closed = true
                        break
                    }
                    j += 1
                }
                appendRun(String(chars[i..<j]), role: .comment)
                if !closed { state = .htmlComment }
                i = j
                continue
            }

            // 3. C-style block comment `/* ... */` (also covers CSS/SCSS/SQL/Rust/Swift/JS/Shaders!)
            if language.supportsCBlockComments && c == "/" && i + 1 < n && chars[i + 1] == "*" {
                var j = i + 2
                var closed = false
                while j < n {
                    if j + 1 < n && chars[j] == "*" && chars[j + 1] == "/" {
                        j += 2
                        closed = true
                        break
                    }
                    j += 1
                }
                appendRun(String(chars[i..<j]), role: .comment)
                if !closed { state = .blockComment }
                i = j
                continue
            }

            // 4. Line comments (`//`, `#`, `--`)
            if (language.supportsSlashLineComments && c == "/" && i + 1 < n && chars[i + 1] == "/")
                || (language.supportsHashComments && c == "#")
                || (language.supportsDashLineComments && c == "-" && i + 1 < n && chars[i + 1] == "-")
            {
                appendRun(String(chars[i..<n]), role: .comment)
                break
            }

            // 5. Triple-quoted strings (`"""..."""` / `'''...'''` in Python/Swift/Kotlin)
            if (language == .python || language == .swift || language == .kotlin)
                && (c == "\"" || c == "'")
                && i + 2 < n && chars[i + 1] == c && chars[i + 2] == c
            {
                var j = i + 3
                var closed = false
                while j < n {
                    if chars[j] == "\\" && j + 1 < n { j += 2; continue }
                    if j + 2 < n && chars[j] == c && chars[j + 1] == c && chars[j + 2] == c {
                        j += 3
                        closed = true
                        break
                    }
                    j += 1
                }
                appendRun(String(chars[i..<j]), role: .string)
                if !closed {
                    state = (c == "\"") ? .tripleDoubleQuote : .tripleSingleQuote
                }
                i = j
                continue
            }

            // 6. Template literal strings (`` `...` `` in JS/TS/Go)
            if c == "`" && (language == .javascript || language == .jsx || language == .typescript || language == .tsx || language == .go) {
                var j = i + 1
                var closed = false
                while j < n {
                    if chars[j] == "\\" && j + 1 < n { j += 2; continue }
                    if chars[j] == "`" {
                        j += 1
                        closed = true
                        break
                    }
                    j += 1
                }
                appendRun(String(chars[i..<j]), role: .string)
                if !closed { state = .backtickTemplate }
                i = j
                continue
            }

            // 7. Quoted strings (with JSON key vs string distinction!)
            if c == "\"" || c == "'" {
                let quote = c
                var j = i + 1
                while j < n {
                    if chars[j] == "\\" && j + 1 < n { j += 2; continue }
                    if chars[j] == quote { j += 1; break }
                    j += 1
                }
                var isJSONKey = false
                if language == .json && quote == "\"" {
                    var k = j
                    while k < n && chars[k].isWhitespace { k += 1 }
                    if k < n && chars[k] == ":" { isJSONKey = true }
                }
                appendRun(String(chars[i..<j]), role: isJSONKey ? .key : .string)
                i = j
                continue
            }

            // 8. HTML / XML / JSX / TSX tags
            if (language == .html || language == .jsx || language == .tsx) && (c == "<" || c == ">") {
                var j = i + 1
                if c == "<" {
                    if j < n && (chars[j] == "/" || chars[j] == "!" || chars[j] == "?") { j += 1 }
                    while j < n && (chars[j].isLetter || chars[j].isNumber || chars[j] == "-" || chars[j] == ":") { j += 1 }
                }
                appendRun(String(chars[i..<j]), role: .tag, bold: true)
                i = j
                continue
            }

            // 9. Numbers (STRICT hex-only `a-f` rule so CSS `100em`/`24deg`/`10px` never get eaten!)
            if c.isNumber && (i == 0 || !(chars[i - 1].isLetter || chars[i - 1] == "_")) {
                var j = i + 1
                if c == "0" && j < n && (chars[j] == "x" || chars[j] == "X") {
                    j += 1
                    while j < n && (chars[j].isHexDigit || chars[j] == "_") { j += 1 }
                } else if c == "0" && j < n && (chars[j] == "b" || chars[j] == "B") {
                    j += 1
                    while j < n && (chars[j] == "0" || chars[j] == "1" || chars[j] == "_") { j += 1 }
                } else {
                    while j < n && (chars[j].isNumber || chars[j] == "_") { j += 1 }
                    if j < n && chars[j] == "." && j + 1 < n && chars[j + 1].isNumber {
                        j += 1
                        while j < n && (chars[j].isNumber || chars[j] == "_") { j += 1 }
                    }
                    if j < n && (chars[j] == "e" || chars[j] == "E") {
                        let expStart = j
                        var k = j + 1
                        if k < n && (chars[k] == "+" || chars[k] == "-") { k += 1 }
                        if k < n && chars[k].isNumber {
                            while k < n && chars[k].isNumber { k += 1 }
                            j = k
                        } else {
                            j = expStart
                        }
                    }
                    if j < n && (chars[j] == "f" || chars[j] == "F" || chars[j] == "u" || chars[j] == "U") {
                        let nextIdx = j + 1
                        if nextIdx >= n || !(chars[nextIdx].isLetter || chars[nextIdx].isNumber || chars[nextIdx] == "_") {
                            j += 1
                        }
                    }
                }
                appendRun(String(chars[i..<j]), role: .number)
                i = j
                continue
            }

            // 10. YAML / TOML keys (`key:`)
            if (language == .yaml || language == .toml) && (c.isLetter || c == "_") {
                var j = i + 1
                while j < n && (chars[j].isLetter || chars[j].isNumber || chars[j] == "_" || chars[j] == "-" || chars[j] == ".") {
                    j += 1
                }
                var k = j
                while k < n && chars[k] == " " { k += 1 }
                let tok = String(chars[i..<j])
                if k < n && (chars[k] == ":" || (language == .toml && chars[k] == "=")) {
                    appendRun(tok, role: .key, bold: true)
                } else if keywords.contains(tok) {
                    appendRun(tok, role: .keyword, bold: true)
                } else {
                    appendRun(tok, role: .ident)
                }
                i = j
                continue
            }

            // 11. Identifiers, Attributes (`@`), C/MSL Preprocessor (`#include`) & Keywords
            if c.isLetter || c == "_" || c == "@" || (language == .css && c == "-")
                || ((language == .c || language == .cpp || language == .glsl || language == .metal || language == .hlsl) && c == "#")
            {
                var j = i + 1
                while j < n && (chars[j].isLetter || chars[j].isNumber || chars[j] == "_" || (language == .css && chars[j] == "-")) {
                    j += 1
                }
                let tok = String(chars[i..<j])
                if tok.hasPrefix("@") || tok.hasPrefix("#") {
                    appendRun(tok, role: .attr, bold: true)
                } else if keywords.contains(tok) {
                    appendRun(tok, role: .keyword, bold: true)
                } else if tok.first?.isUppercase == true {
                    appendRun(tok, role: .type)
                } else {
                    appendRun(tok, role: .ident)
                }
                i = j
                continue
            }

            // 12. Punctuation / Whitespace
            var j = i + 1
            while j < n
                && !chars[j].isLetter
                && !chars[j].isNumber
                && chars[j] != "_"
                && chars[j] != "\""
                && chars[j] != "'"
                && chars[j] != "`"
                && chars[j] != "/"
                && chars[j] != "#"
                && chars[j] != "<"
                && chars[j] != "@"
                && chars[j] != "-"
            {
                j += 1
            }
            appendRun(String(chars[i..<j]), role: .punct)
            i = j
        }
        return runs
    }

    private static func tokenizeMarkdownLine(_ line: String, state: inout LexerState) -> [HighlightRun] {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("```") {
            state = (state == .backtickTemplate) ? .normal : .backtickTemplate
            return [HighlightRun(text: line, role: .attr, bold: false)]
        }
        if state == .backtickTemplate {
            return [HighlightRun(text: line, role: .type, bold: false)]
        }
        if trimmed.hasPrefix("#") {
            return [HighlightRun(text: line, role: .heading, bold: true)]
        }
        if trimmed.hasPrefix(">") {
            return [HighlightRun(text: line, role: .comment, bold: false)]
        }
        return [HighlightRun(text: line, role: .ident, bold: false)]
    }
}

// MARK: - Native Read-Only NSTextView with Synchronized Line-Number Gutter (Multi-Line Drag Select + ⌘C)

fileprivate final class CodeLineNumberRulerView: NSRulerView {
    weak var textView: NSTextView?
    var isDark: Bool = true
    var matchLines: Set<Int> = []
    var activeHitLine: Int = -1

    init(scrollView: NSScrollView, textView: NSTextView) {
        self.textView = textView
        super.init(scrollView: scrollView, orientation: .verticalRuler)
        self.clientView = textView
        self.ruleThickness = 46
    }

    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func drawHashMarksAndLabels(in rect: NSRect) {
        guard let tv = textView,
              let layoutManager = tv.layoutManager,
              let textContainer = tv.textContainer
        else { return }

        let bgColor = isDark ? NSColor(white: 0.09, alpha: 0.96) : NSColor(white: 0.94, alpha: 1.0)
        bgColor.setFill()
        rect.fill()

        let sepColor = isDark ? NSColor.white.withAlphaComponent(0.08) : NSColor.black.withAlphaComponent(0.08)
        sepColor.setFill()
        NSRect(x: bounds.maxX - 1, y: rect.minY, width: 1, height: rect.height).fill()

        let visibleRect = scrollView?.contentView.bounds ?? tv.visibleRect
        let visibleGlyphRange = layoutManager.glyphRange(forBoundingRect: visibleRect, in: textContainer)
        let firstCharIdx = layoutManager.characterIndexForGlyph(at: visibleGlyphRange.location)

        let nsText = tv.string as NSString
        var lineNum = 1
        var scanPos = 0
        while scanPos < firstCharIdx && scanPos < nsText.length {
            let lineRange = nsText.lineRange(for: NSRange(location: scanPos, length: 0))
            scanPos = NSMaxRange(lineRange)
            lineNum += 1
        }

        let font = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
        let normalColor = isDark ? NSColor.white.withAlphaComponent(0.36) : NSColor.black.withAlphaComponent(0.40)
        let activeColor = isDark ? NSColor.systemCyan : NSColor.systemBlue
        let matchColor = isDark ? NSColor.systemYellow : NSColor.systemOrange
        let containerOriginY = tv.textContainerOrigin.y

        var glyphIdx = visibleGlyphRange.location
        let maxGlyph = NSMaxRange(visibleGlyphRange)
        while glyphIdx < maxGlyph {
            let charIdx = layoutManager.characterIndexForGlyph(at: glyphIdx)
            let lineRange = nsText.lineRange(for: NSRange(location: charIdx, length: 0))
            let lineGlyphRange = layoutManager.glyphRange(forCharacterRange: lineRange, actualCharacterRange: nil)
            var effectiveRange = NSRange()
            let lineRect = layoutManager.lineFragmentRect(forGlyphAt: lineGlyphRange.location, effectiveRange: &effectiveRange)
            let yPos = lineRect.minY + containerOriginY - visibleRect.minY

            let zeroIdx = lineNum - 1
            let color: NSColor = (zeroIdx == activeHitLine) ? activeColor : (matchLines.contains(zeroIdx) ? matchColor : normalColor)
            let label = "\(lineNum)" as NSString
            let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
            let size = label.size(withAttributes: attrs)
            let drawPt = NSPoint(
                x: ruleThickness - size.width - 8,
                y: yPos + max(0, (lineRect.height - size.height) * 0.5) - 1
            )
            label.draw(at: drawPt, withAttributes: attrs)

            lineNum += 1
            glyphIdx = NSMaxRange(lineGlyphRange)
            if glyphIdx <= lineGlyphRange.location { break }
        }
    }
}

struct SelectableCodeTextView: NSViewRepresentable {
    let lines: [String]
    let language: CodeLanguage
    let isDark: Bool
    let lineWrap: Bool
    let matchLines: [Int]
    let activeHitLine: Int
    let scrollTargetLine: Int?
    let scrollRequestId: UInt64

    final class Coordinator {
        var lastRenderKey: String = ""
        var lastScrollRequestId: UInt64 = 0
        fileprivate weak var rulerView: CodeLineNumberRulerView?
        var boundsObserver: NSObjectProtocol?

        deinit {
            if let obs = boundsObserver {
                NotificationCenter.default.removeObserver(obs)
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = !lineWrap
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder

        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        textView.isEditable = false
        textView.isSelectable = true
        textView.allowsUndo = false
        textView.isRichText = true
        textView.drawsBackground = false
        textView.textContainerInset = NSSize(width: 10, height: 10)
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isVerticallyResizable = true
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        applyWrapMode(lineWrap, to: textView, in: scrollView)

        scrollView.documentView = textView

        let ruler = CodeLineNumberRulerView(scrollView: scrollView, textView: textView)
        scrollView.verticalRulerView = ruler
        scrollView.hasVerticalRuler = true
        scrollView.rulersVisible = true
        context.coordinator.rulerView = ruler

        scrollView.contentView.postsBoundsChangedNotifications = true
        context.coordinator.boundsObserver = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: scrollView.contentView,
            queue: .main
        ) { [weak ruler] _ in
            ruler?.needsDisplay = true
        }

        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = scrollView.documentView as? NSTextView else { return }
        applyWrapMode(lineWrap, to: textView, in: scrollView)

        let matchSet = Set(matchLines)
        let ruler = context.coordinator.rulerView
        ruler?.isDark = isDark
        ruler?.matchLines = matchSet
        ruler?.activeHitLine = activeHitLine
        let digits = max(3, String(max(1, lines.count)).count)
        let desiredThickness = CGFloat(digits * 8 + 18)
        if let ruler, abs(ruler.ruleThickness - desiredThickness) > 0.5 {
            ruler.ruleThickness = desiredThickness
        }

        let contentHash = lines.count <= 2000 ? lines.joined(separator: "\n").hashValue : (lines.count ^ (lines.first?.hashValue ?? 0) ^ (lines.last?.hashValue ?? 0))
        let renderKey = "\(lines.count)|\(contentHash)|\(language.rawValue)|\(isDark)|\(matchLines.count)|\(activeHitLine)"
        if context.coordinator.lastRenderKey != renderKey {
            context.coordinator.lastRenderKey = renderKey
            let savedSelection = textView.selectedRange()
            let savedOrigin = scrollView.contentView.bounds.origin
            let attr = CodeSyntaxHighlighter.highlightNSAttributedString(
                lines: lines,
                language: language,
                isDark: isDark,
                fontSize: 12,
                matchLines: matchSet,
                activeHitLine: activeHitLine
            )
            textView.textStorage?.setAttributedString(attr)
            let maxLen = (textView.string as NSString).length
            if savedSelection.location + savedSelection.length <= maxLen {
                textView.setSelectedRange(savedSelection)
            }
            scrollView.contentView.scroll(to: savedOrigin)
            scrollView.reflectScrolledClipView(scrollView.contentView)
            ruler?.needsDisplay = true
        }

        if context.coordinator.lastScrollRequestId != scrollRequestId {
            context.coordinator.lastScrollRequestId = scrollRequestId
            if let targetLine = scrollTargetLine, targetLine >= 0, targetLine < lines.count {
                scrollToLine(targetLine, in: textView)
                ruler?.needsDisplay = true
            }
        }
    }

    private func applyWrapMode(_ wrap: Bool, to textView: NSTextView, in scrollView: NSScrollView) {
        scrollView.hasHorizontalScroller = !wrap
        if wrap {
            textView.isHorizontallyResizable = false
            textView.textContainer?.widthTracksTextView = true
            let contentW = max(200, scrollView.contentSize.width)
            textView.frame.size.width = contentW
            textView.textContainer?.containerSize = NSSize(width: contentW, height: CGFloat.greatestFiniteMagnitude)
        } else {
            textView.isHorizontallyResizable = true
            textView.textContainer?.widthTracksTextView = false
            textView.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        }
    }

    private func scrollToLine(_ lineIdx: Int, in textView: NSTextView) {
        let ns = textView.string as NSString
        var curLine = 0
        var pos = 0
        while curLine < lineIdx && pos < ns.length {
            let r = ns.lineRange(for: NSRange(location: pos, length: 0))
            pos = NSMaxRange(r)
            curLine += 1
        }
        let targetRange = ns.lineRange(for: NSRange(location: min(pos, ns.length), length: 0))
        textView.scrollRangeToVisible(targetRange)
    }
}

// MARK: - Honest CSS Custom Properties & Design Token Extractor

private struct CSSCustomProperty: Identifiable, Sendable {
    let id: String
    let name: String
    let value: String
    let colorRGB: DesignAtomColorMath.RGB?
}

private struct CSSParsedInspection: Sendable {
    let customProperties: [CSSCustomProperty]
    let colorSwatches: [(raw: String, hex: String, rgb: DesignAtomColorMath.RGB)]
    let spacingAndTypeTokens: [(property: String, value: String)]
    let selectorCount: Int

    static let empty = CSSParsedInspection(
        customProperties: [],
        colorSwatches: [],
        spacingAndTypeTokens: [],
        selectorCount: 0
    )
}

private enum CSSStyleInspector {
    private static let customPropRegex = try? NSRegularExpression(pattern: #"(--[A-Za-z0-9_-]+)\s*:\s*([^;{}]+);"#)
    private static let colorTokenRegex = try? NSRegularExpression(pattern: #"(?i)(#[0-9a-f]{3,8}\b|rgba?\([^)]+\)|hsla?\([^)]+\)|oklch\([^)]+\))"#)
    private static let metricPropRegex = try? NSRegularExpression(pattern: #"(?i)\b(font-size|border-radius|gap|padding|margin|line-height|letter-spacing)\s*:\s*([^;{}]+);"#)

    static func parse(_ css: String) -> CSSParsedInspection {
        let bounded = String(css.prefix(512 * 1024))
        let ns = bounded as NSString
        let fullRange = NSRange(location: 0, length: ns.length)

        var props: [CSSCustomProperty] = []
        var seenPropNames = Set<String>()
        if let re = customPropRegex {
            for m in re.matches(in: bounded, range: fullRange) where props.count < 80 {
                guard m.numberOfRanges >= 3 else { continue }
                let name = ns.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
                let val = ns.substring(with: m.range(at: 2)).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty, !val.isEmpty, seenPropNames.insert(name).inserted else { continue }
                let rgb = DesignAtomColorMath.parseCSSColor(val)
                props.append(CSSCustomProperty(id: name, name: name, value: val, colorRGB: rgb))
            }
        }

        var swatches: [(raw: String, hex: String, rgb: DesignAtomColorMath.RGB)] = []
        var seenHex = Set<String>()
        if let re = colorTokenRegex {
            for m in re.matches(in: bounded, range: fullRange) where swatches.count < 48 {
                let raw = ns.substring(with: m.range).trimmingCharacters(in: .whitespacesAndNewlines)
                if let rgb = DesignAtomColorMath.parseCSSColor(raw) {
                    let hex = DesignAtomColorMath.formatHex(rgb)
                    if seenHex.insert(hex).inserted {
                        swatches.append((raw: raw, hex: hex, rgb: rgb))
                    }
                }
            }
        }

        var metrics: [(property: String, value: String)] = []
        var seenMetric = Set<String>()
        if let re = metricPropRegex {
            for m in re.matches(in: bounded, range: fullRange) where metrics.count < 36 {
                guard m.numberOfRanges >= 3 else { continue }
                let p = ns.substring(with: m.range(at: 1)).lowercased()
                let v = ns.substring(with: m.range(at: 2)).trimmingCharacters(in: .whitespacesAndNewlines)
                let key = "\(p):\(v)"
                if seenMetric.insert(key).inserted {
                    metrics.append((property: p, value: v))
                }
            }
        }

        let selectorCount = bounded.filter { $0 == "{" }.count
        return CSSParsedInspection(
            customProperties: props,
            colorSwatches: swatches,
            spacingAndTypeTokens: metrics,
            selectorCount: selectorCount
        )
    }
}

// MARK: - Phase 4 D7 Code Snippet & Safe Split-Preview Stage

struct CodeSandboxStageView: View {
    let context: AssetStageContext
    let primaryURL: URL?
    let onCopyText: (String) -> Void
    var appState: AppState? = nil
    var onSaveVirtualBody: ((String) -> Void)? = nil
    var onToast: ((String, ToastSeverity) -> Void)? = nil

    @Environment(\.colorScheme) private var colorScheme

    private enum SafePreviewKind {
        case none
        case sandboxedHTML
        case cssTokens
        case sanitizedSVG
        case metalShader
    }

    private enum SVGPreviewStatus {
        case loading
        case rendered(NSImage)
        case sanitizerRejected
        case rasterFailed
    }

    @ViewState private var codeText: String = ""
    @ViewState private var formattedJSONText: String? = nil
    @ViewState private var isJSONFormatted: Bool = false
    @ViewState private var rawLines: [String] = []
    @ViewState private var visibleLineLimit: Int = 2000
    @ViewState private var lineWrapEnabled: Bool = false
    @ViewState private var isLoadingCode: Bool = true

    // In-file search (⌘F)
    @ViewState private var showFindBar: Bool = false
    @ViewState private var findQuery: String = ""
    @ViewState private var findMatchLines: [Int] = []
    @ViewState private var findCursor: Int = 0
    @ViewState private var scrollTargetLine: Int? = nil
    @ViewState private var scrollRequestId: UInt64 = 0
    @FocusState private var isFindFocused: Bool

    // Virtual snippet edit mode
    @ViewState private var isEditingVirtual: Bool = false
    @ViewState private var editDraft: String = ""

    @ViewState private var showSplitPreview: Bool = true
    @ViewState private var svgStatus: SVGPreviewStatus = .loading
    @ViewState private var cssInspection: CSSParsedInspection = .empty
    @ViewState private var tempHTMLPreviewURL: URL? = nil
    @ViewState private var loadTask: Task<Void, Never>? = nil

    private var isDark: Bool { colorScheme == .dark }

    private var normExt: String {
        AssetTaxonomy.normalizeExt(context.ext)
    }

    private var language: CodeLanguage {
        CodeLanguage.detect(ext: normExt, hint: context.domainMeta?.codeLang)
    }

    private var isJSONLike: Bool {
        language == .json || normExt == "json" || normExt == "jsonc"
    }

    private var activeDisplayText: String {
        if isJSONFormatted, let formattedJSONText {
            return formattedJSONText
        }
        return codeText
    }

    private var isVirtualAsset: Bool {
        context.representation == .virtual || context.payload != nil
    }

    private var previewKind: SafePreviewKind {
        if normExt == "svg" || (language == .html && codeText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("<svg")) {
            return .sanitizedSVG
        }
        if normExt == "css" || normExt == "scss" || normExt == "less" || language == .css {
            return .cssTokens
        }
        if normExt == "html" || normExt == "htm" || language == .html {
            return .sandboxedHTML
        }
        if context.traits.contains(.shaderLive) || language == .metal || language == .glsl || language == .wgsl || language == .hlsl {
            return .metalShader
        }
        return .none
    }

    private var cardBackground: Color {
        isDark ? Color(white: 0.11).opacity(0.96) : Color(nsColor: .windowBackgroundColor).opacity(0.98)
    }

    private var surfaceFill: Color {
        isDark ? Color.black.opacity(0.42) : Color(nsColor: .textBackgroundColor)
    }

    private var chipFill: Color {
        isDark ? Color.white.opacity(0.11) : Color.black.opacity(0.06)
    }

    private var borderColor: Color {
        isDark ? Color.white.opacity(0.14) : Color.black.opacity(0.12)
    }

    var body: some View {
        VStack(spacing: 10) {
            headerBar

            if showFindBar {
                findBar
            }

            // Main Split Body: Code Editor/Viewer Pane + Optional Safe Preview Pane
            HStack(spacing: 12) {
                if isEditingVirtual {
                    virtualEditorPane
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    codeListingPane
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }

                if showSplitPreview && previewKind != .none {
                    safePreviewPane
                        .frame(minWidth: 320, maxWidth: 460, maxHeight: .infinity)
                }
            }
            .frame(minHeight: 360, maxHeight: 560)
        }
        .padding(20)
        .frame(maxWidth: showSplitPreview && previewKind != .none ? 1140 : 900, maxHeight: 700)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(cardBackground)
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(borderColor, lineWidth: 1)
                )
        )
        .shadow(color: .black.opacity(isDark ? 0.45 : 0.18), radius: 28, y: 12)
        .onAppear { loadCodeAndPreview() }
        .troveOnChange(of: context.itemId) { _, _ in loadCodeAndPreview() }
        .troveOnChange(of: primaryURL) { _, _ in loadCodeAndPreview() }
        .troveOnChange(of: findQuery) { _, _ in recomputeFindMatches() }
        .troveOnChange(of: appState?.isWritable ?? true) { _, writable in
            if !writable && isEditingVirtual {
                isEditingVirtual = false
                editDraft = codeText
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .troveLightboxEscapePressed)) { note in
            if showFindBar {
                showFindBar = false
                findQuery = ""
                findMatchLines = []
                if let box = note.object as? LightboxEscapeConsumeBox {
                    box.consumed = true
                }
            } else if isEditingVirtual {
                isEditingVirtual = false
                editDraft = codeText
                if let box = note.object as? LightboxEscapeConsumeBox {
                    box.consumed = true
                }
            }
        }
        .troveOnKeyPress(characters: CharacterSet(charactersIn: "fF")) { press in
            if press.modifiers.contains(.command) {
                showFindBar = true
                isFindFocused = true
                return .handled
            }
            return .ignored
        }
        .troveOnKeyPress(characters: CharacterSet(charactersIn: "sS")) { press in
            if press.modifiers.contains(.command) && isEditingVirtual {
                saveVirtualEdit()
                return .handled
            }
            return .ignored
        }
        .onDisappear {
            loadTask?.cancel()
            cleanupTempHTML()
        }
    }

    private var headerBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "chevron.left.forwardslash.chevron.right")
                .font(.title3.weight(.semibold))
                .foregroundStyle(.mint)

            VStack(alignment: .leading, spacing: 2) {
                Text(context.name.isEmpty ? (primaryURL?.lastPathComponent ?? "Code Snippet") : context.name)
                    .font(.headline)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                HStack(spacing: 6) {
                    badge(language.displayName, tint: .mint)
                    badge(TroveL10n.f("code.line_count", fallback: "%d 行", rawLines.count), tint: .secondary)
                    if previewKind == .cssTokens {
                        badge(TroveL10n.t("code.css_inspector", fallback: "样式令牌解析"), tint: .purple)
                    } else if previewKind != .none {
                        badge(TroveL10n.t("code.sandbox_preview", fallback: "安全沙箱预览"), tint: .cyan)
                    }
                }
            }

            Spacer(minLength: 6)

            // JSON Pretty-Printer toggle
            if isJSONLike && !isEditingVirtual {
                Button {
                    toggleJSONFormatting()
                } label: {
                    Label(
                        isJSONFormatted
                            ? TroveL10n.t("code.json_raw", fallback: "原始 JSON")
                            : TroveL10n.t("code.json_format", fallback: "格式化 JSON"),
                        systemImage: "curlybraces"
                    )
                    .font(.caption.weight(.medium))
                    .foregroundStyle(isJSONFormatted ? .mint : .primary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(isJSONFormatted ? Color.mint.opacity(0.20) : chipFill, in: Capsule())
                }
                .buttonStyle(.plain)
                .help(TroveL10n.t("code.json_format_help", fallback: "一键美化压缩的 JSON/JSONC"))
            }

            // Search toggle (⌘F)
            Button {
                showFindBar.toggle()
                if showFindBar { isFindFocused = true }
            } label: {
                Image(systemName: "magnifyingglass")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(showFindBar ? .cyan : .primary.opacity(0.85))
                    .frame(width: 28, height: 26)
                    .background(showFindBar ? Color.cyan.opacity(0.22) : chipFill, in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(TroveL10n.t("code.find_help", fallback: "在代码内搜索 (⌘F)"))
            .help(TroveL10n.t("code.find_help", fallback: "在代码内搜索 (⌘F)"))

            // Line wrap toggle
            Button {
                lineWrapEnabled.toggle()
            } label: {
                Image(systemName: "text.word.spacing")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(lineWrapEnabled ? .mint : .primary.opacity(0.85))
                    .frame(width: 28, height: 26)
                    .background(lineWrapEnabled ? Color.mint.opacity(0.22) : chipFill, in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(TroveL10n.t("code.wrap_help", fallback: "切换自动换行"))
            .help(TroveL10n.t("code.wrap_help", fallback: "切换自动换行"))

            if isVirtualAsset && (appState != nil || onSaveVirtualBody != nil) {
                let isWritable = appState?.isWritable ?? true
                Button {
                    guard isWritable else {
                        if let appState {
                            onToast?(appState.readOnlyReasonMessage, .warning)
                        }
                        return
                    }
                    if isEditingVirtual {
                        saveVirtualEdit()
                    } else {
                        editDraft = codeText
                        isEditingVirtual = true
                    }
                } label: {
                    Label(
                        isEditingVirtual
                            ? TroveL10n.t("common.save", fallback: "保存")
                            : TroveL10n.t("common.edit", fallback: "编辑"),
                        systemImage: isEditingVirtual ? "checkmark.circle.fill" : "pencil"
                    )
                    .font(.caption.weight(.medium))
                    .foregroundStyle(isEditingVirtual ? .white : .primary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(isEditingVirtual ? Color.green.opacity(0.82) : chipFill, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(!isWritable)
                .opacity(isWritable ? 1.0 : 0.45)
                .help(isWritable
                    ? TroveL10n.t("code.edit_help", fallback: "编辑内联代码片段 (⌘S 保存)")
                    : (appState?.readOnlyReasonMessage ?? ""))
            }

            if previewKind != .none {
                Button {
                    showSplitPreview.toggle()
                } label: {
                    Label(
                        showSplitPreview
                            ? TroveL10n.t("code.hide_preview", fallback: "隐藏分屏预览")
                            : TroveL10n.t("code.show_preview", fallback: "开启分屏预览"),
                        systemImage: "rectangle.split.2x1"
                    )
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(showSplitPreview ? Color.cyan.opacity(0.24) : chipFill, in: Capsule())
                }
                .buttonStyle(.plain)
            }

            Button {
                onCopyText(isEditingVirtual ? editDraft : activeDisplayText)
            } label: {
                Label(TroveL10n.t("code.copy", fallback: "复制代码"), systemImage: "doc.on.doc")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 5.5)
                    .background(Color.accentColor, in: Capsule())
            }
            .buttonStyle(.plain)
        }
    }

    private var findBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.caption)
                .foregroundStyle(.cyan)
            TextField(TroveL10n.t("code.find_placeholder", fallback: "搜索代码内容…"), text: $findQuery)
                .textFieldStyle(.plain)
                .font(.caption.monospaced())
                .foregroundStyle(.primary)
                .focused($isFindFocused)
                .onSubmit { stepFindMatch(1) }
                .troveOnKeyPress(.escape) {
                    if showFindBar {
                        showFindBar = false
                        findQuery = ""
                        findMatchLines = []
                        return .handled
                    }
                    return .ignored
                }

            if !findQuery.isEmpty {
                Text(findMatchLines.isEmpty ? "0/0" : "\(findCursor + 1)/\(findMatchLines.count)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(findMatchLines.isEmpty ? .orange : .cyan)
                Button { stepFindMatch(-1) } label: {
                    Image(systemName: "chevron.up")
                        .font(.caption2)
                        .frame(minWidth: 24, minHeight: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(TroveL10n.t("code.find_prev", fallback: "上一处匹配"))
                .accessibilityLabel(TroveL10n.t("code.find_prev", fallback: "上一处匹配"))
                .disabled(findMatchLines.isEmpty)
                Button { stepFindMatch(1) } label: {
                    Image(systemName: "chevron.down")
                        .font(.caption2)
                        .frame(minWidth: 24, minHeight: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(TroveL10n.t("code.find_next", fallback: "下一处匹配"))
                .accessibilityLabel(TroveL10n.t("code.find_next", fallback: "下一处匹配"))
                .disabled(findMatchLines.isEmpty)
            }

            Button {
                showFindBar = false
                findQuery = ""
                findMatchLines = []
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 24, minHeight: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(TroveL10n.t("common.close", fallback: "关闭"))
            .accessibilityLabel(TroveL10n.t("common.close", fallback: "关闭"))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(surfaceFill, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(Color.cyan.opacity(0.36), lineWidth: 0.7)
        )
    }

    private var virtualEditorPane: some View {
        VStack(spacing: 0) {
            TextEditor(text: $editDraft)
                .font(.system(size: 12, design: .monospaced))
                .scrollContentBackground(.hidden)
                .foregroundStyle(.primary)
                .padding(10)
            HStack {
                Text(TroveL10n.t("code.edit_hint", fallback: "正在编辑内联代码片段 · ⌘S 保存 · Esc 取消"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                Button(TroveL10n.t("common.cancel", fallback: "取消")) {
                    isEditingVirtual = false
                    editDraft = codeText
                }
                .buttonStyle(.plain)
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(chipFill)
        }
        .background(surfaceFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.green.opacity(0.42), lineWidth: 0.9)
        )
    }

    private var codeListingPane: some View {
        let total = rawLines.count
        let shownCount = min(total, visibleLineLimit)
        let visibleSlice = shownCount == total ? rawLines : Array(rawLines.prefix(shownCount))
        let activeHitLine = findMatchLines.indices.contains(findCursor) ? findMatchLines[findCursor] : -1

        return VStack(spacing: 0) {
            SelectableCodeTextView(
                lines: visibleSlice,
                language: language,
                isDark: isDark,
                lineWrap: lineWrapEnabled,
                matchLines: findMatchLines,
                activeHitLine: activeHitLine,
                scrollTargetLine: scrollTargetLine,
                scrollRequestId: scrollRequestId
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if total > shownCount {
                HStack(spacing: 8) {
                    Image(systemName: "scissors")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                    Text(TroveL10n.f("code.truncated_banner", fallback: "当前仅显示前 %d / %d 行以保持流畅", shownCount, total))
                        .font(.caption2)
                        .foregroundStyle(.orange)
                    Spacer()
                    Button(TroveL10n.t("code.load_more", fallback: "加载更多 (+2000 行)")) {
                        visibleLineLimit = min(total, visibleLineLimit + 2000)
                    }
                    .buttonStyle(.plain)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.cyan)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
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
    private var safePreviewPane: some View {
        switch previewKind {
        case .sandboxedHTML:
            if let htmlPath = tempHTMLPreviewURL?.path ?? ((normExt == "html" || normExt == "htm") ? primaryURL?.path : nil) {
                SandboxedWebStageView(
                    assetPath: htmlPath,
                    kind: .htmlSnippet,
                    title: context.name,
                    subtitle: TroveL10n.t("code.offline_preview", fallback: "禁网安全预览")
                )
            } else if isLoadingCode {
                ProgressView(TroveL10n.t("code.preparing_sandbox", fallback: "准备安全沙箱…"))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(surfaceFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            } else {
                VStack(spacing: 8) {
                    Image(systemName: "doc.plaintext")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                    Text(TroveL10n.t("code.empty_html_preview", fallback: "HTML 内容为空，编辑并保存后将自动在禁网沙箱渲染"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 16)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(surfaceFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(borderColor, lineWidth: 0.75)
                )
            }

        case .cssTokens:
            cssInspectorPane

        case .sanitizedSVG:
            VStack(spacing: 8) {
                switch svgStatus {
                case .sanitizerRejected:
                    Image(systemName: "shield.slash.fill")
                        .font(.title2)
                        .foregroundStyle(.orange)
                    Text(TroveL10n.t("code.svg_rejected", fallback: "SVGSanitizer 已拦截不安全节点（脚本 / XXE / 外部引用）"))
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 14)
                case .rasterFailed:
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.title2)
                        .foregroundStyle(.yellow)
                    Text(TroveL10n.t("code.svg_raster_failed", fallback: "SVG 已通过安全净化，但系统光栅化渲染失败（可能包含不支持的滤镜或畸形路径）"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 14)
                case .rendered(let img):
                    Image(nsImage: img)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .padding(16)
                case .loading:
                    ProgressView(TroveL10n.t("code.svg_sanitizing", fallback: "SVGSanitizer 净化渲染中…"))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(surfaceFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(borderColor, lineWidth: 0.75)
            )

        case .metalShader:
            MetalShaderSandboxView(
                shaderURL: primaryURL,
                initialSource: codeText,
                title: context.name,
                embeddedCompact: true,
                onToast: onToast
            )

        case .none:
            EmptyView()
        }
    }

    private var cssInspectorPane: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 8) {
                    Image(systemName: "paintpalette.fill")
                        .font(.subheadline)
                        .foregroundStyle(.purple)
                    Text(TroveL10n.t("code.css_inspector_title", fallback: "CSS 样式令牌解析"))
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    Spacer()
                    badge(TroveL10n.f("code.css_blocks", fallback: "%d 规则块", cssInspection.selectorCount), tint: .purple)
                }

                if cssInspection.colorSwatches.isEmpty && cssInspection.customProperties.isEmpty && cssInspection.spacingAndTypeTokens.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "doc.text.magnifyingglass")
                            .font(.title2)
                            .foregroundStyle(.secondary)
                        Text(TroveL10n.t("code.css_no_tokens", fallback: "未检测到 CSS 变量（--*）、色值或间距/字号声明"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 36)
                }

                if !cssInspection.colorSwatches.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(TroveL10n.f("code.css_colors_count", fallback: "提取色板 (%d)", cssInspection.colorSwatches.count))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 112), spacing: 8)], spacing: 8) {
                            ForEach(cssInspection.colorSwatches, id: \.hex) { swatch in
                                Button {
                                    onCopyText(swatch.hex)
                                    onToast?(TroveL10n.f("common.copied_value", fallback: "已复制 %@", swatch.hex), .info)
                                } label: {
                                    HStack(spacing: 6) {
                                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                                            .fill(Color(red: swatch.rgb.r, green: swatch.rgb.g, blue: swatch.rgb.b))
                                            .frame(width: 18, height: 18)
                                            .overlay(
                                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                                    .strokeBorder(borderColor, lineWidth: 0.6)
                                            )
                                        Text(swatch.hex)
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                    }
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 6)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(chipFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }

                if !cssInspection.customProperties.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(TroveL10n.f("code.css_vars_count", fallback: "CSS 自定义属性 (%d)", cssInspection.customProperties.count))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        ForEach(cssInspection.customProperties) { prop in
                            Button {
                                onCopyText("var(\(prop.name))")
                                onToast?(TroveL10n.f("common.copied_value", fallback: "已复制 var(%@)", prop.name), .info)
                            } label: {
                                HStack(spacing: 8) {
                                    if let rgb = prop.colorRGB {
                                        Circle()
                                            .fill(Color(red: rgb.r, green: rgb.g, blue: rgb.b))
                                            .frame(width: 12, height: 12)
                                            .overlay(Circle().strokeBorder(borderColor, lineWidth: 0.5))
                                    }
                                    Text(prop.name)
                                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(.purple)
                                        .lineLimit(1)
                                    Spacer(minLength: 4)
                                    Text(prop.value)
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                .padding(.horizontal, 9)
                                .padding(.vertical, 5)
                                .background(chipFill, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                if !cssInspection.spacingAndTypeTokens.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(TroveL10n.f("code.css_metrics_count", fallback: "字号 / 间距 / 圆角 (%d)", cssInspection.spacingAndTypeTokens.count))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        ForEach(Array(cssInspection.spacingAndTypeTokens.enumerated()), id: \.offset) { _, row in
                            HStack(spacing: 8) {
                                Text(row.property)
                                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                Spacer(minLength: 4)
                                Text(row.value)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(chipFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        }
                    }
                }
            }
            .padding(14)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(surfaceFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(borderColor, lineWidth: 0.75)
        )
    }

    @ViewBuilder
    private func badge(_ text: String, tint: Color) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .semibold, design: .monospaced))
            .foregroundStyle(tint)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(tint.opacity(0.16), in: Capsule())
    }

    private func toggleJSONFormatting() {
        if isJSONFormatted {
            isJSONFormatted = false
            rawLines = codeText.isEmpty ? [] : codeText.components(separatedBy: .newlines)
            recomputeFindMatches()
            return
        }
        if let cached = formattedJSONText {
            isJSONFormatted = true
            rawLines = cached.isEmpty ? [] : cached.components(separatedBy: .newlines)
            recomputeFindMatches()
            return
        }
        guard let pretty = Self.prettyPrintJSON(codeText) else {
            onToast?(TroveL10n.t("code.json_invalid", fallback: "JSON 解析失败，请检查语法"), .warning)
            return
        }
        formattedJSONText = pretty
        isJSONFormatted = true
        rawLines = pretty.isEmpty ? [] : pretty.components(separatedBy: .newlines)
        recomputeFindMatches()
    }

    private nonisolated static func prettyPrintJSON(_ source: String) -> String? {
        func tryFormat(_ text: String) -> String? {
            guard let data = text.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]),
                  JSONSerialization.isValidJSONObject(obj),
                  let out = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]),
                  let str = String(data: out, encoding: .utf8)
            else { return nil }
            return str
        }
        if let direct = tryFormat(source) { return direct }
        // JSONC fallback: strip // and /* */ comments outside string literals
        var stripped = ""
        stripped.reserveCapacity(source.count)
        let chars = Array(source)
        var i = 0
        var inString = false
        while i < chars.count {
            let c = chars[i]
            if inString {
                stripped.append(c)
                if c == "\\" && i + 1 < chars.count {
                    i += 1
                    stripped.append(chars[i])
                } else if c == "\"" {
                    inString = false
                }
                i += 1
                continue
            }
            if c == "\"" {
                inString = true
                stripped.append(c)
                i += 1
                continue
            }
            if c == "/" && i + 1 < chars.count && chars[i + 1] == "/" {
                i += 2
                while i < chars.count && chars[i] != "\n" { i += 1 }
                continue
            }
            if c == "/" && i + 1 < chars.count && chars[i + 1] == "*" {
                i += 2
                while i + 1 < chars.count && !(chars[i] == "*" && chars[i + 1] == "/") { i += 1 }
                i = min(chars.count, i + 2)
                continue
            }
            stripped.append(c)
            i += 1
        }
        return tryFormat(stripped)
    }

    private func recomputeFindMatches() {
        let q = findQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else {
            findMatchLines = []
            findCursor = 0
            return
        }
        var hits: [Int] = []
        for (i, line) in rawLines.enumerated() {
            if line.lowercased().contains(q) {
                hits.append(i)
            }
        }
        findMatchLines = hits
        findCursor = 0
        if let first = hits.first {
            scrollToMatchLine(first)
        }
    }

    private func stepFindMatch(_ delta: Int) {
        guard !findMatchLines.isEmpty else { return }
        findCursor = ((findCursor + delta) % findMatchLines.count + findMatchLines.count) % findMatchLines.count
        scrollToMatchLine(findMatchLines[findCursor])
    }

    private func scrollToMatchLine(_ line: Int) {
        if line >= visibleLineLimit {
            visibleLineLimit = min(rawLines.count, line + 500)
        }
        scrollTargetLine = line
        scrollRequestId &+= 1
    }

    private nonisolated static func buildPreviewArtifacts(
        text: String,
        ext: String,
        lang: CodeLanguage,
        hasPrimaryFile: Bool
    ) -> (svgStatus: SVGPreviewStatus, htmlTemp: URL?, cssInspection: CSSParsedInspection) {
        var nextSVGStatus: SVGPreviewStatus = .loading
        var htmlTemp: URL? = nil
        var cssInfo: CSSParsedInspection = .empty

        let trimmedLower = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if ext == "svg" || trimmedLower.hasPrefix("<svg") {
            if let data = text.data(using: .utf8) {
                if let safeData = SVGSanitizer.sanitize(data) {
                    if let cg = MediaImageDecoder.rasterizeSVG(data: safeData, targetPixelSize: 1024) {
                        nextSVGStatus = .rendered(NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height)))
                    } else {
                        nextSVGStatus = .rasterFailed
                    }
                } else {
                    nextSVGStatus = .sanitizerRejected
                }
            } else {
                nextSVGStatus = .sanitizerRejected
            }
        } else if ext == "css" || ext == "scss" || ext == "less" || lang == .css {
            cssInfo = CSSStyleInspector.parse(text)
        } else if (ext == "html" || ext == "htm" || lang == .html), !text.isEmpty {
            // Virtual HTML snippets (primaryURL == nil) or non-.html extensions with HTML content
            // must be written to a sandboxed temp .html file so SandboxedWebStageView renders immediately.
            let needsTemp = !hasPrimaryFile || (ext != "html" && ext != "htm")
            if needsTemp {
                let dir = FileManager.default.temporaryDirectory.appendingPathComponent("trove-code-preview", isDirectory: true)
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let tmp = dir.appendingPathComponent("preview_\(UUID().uuidString).html")
                if let d = text.data(using: .utf8), (try? d.write(to: tmp, options: .atomic)) != nil {
                    htmlTemp = tmp
                }
            }
        }
        return (nextSVGStatus, htmlTemp, cssInfo)
    }

    private func saveVirtualEdit() {
        if let appState {
            guard appState.isWritable else {
                onToast?(appState.readOnlyReasonMessage, .warning)
                return
            }
            appState.updateVirtualAsset(id: context.itemId, bodyText: editDraft)
        } else if let onSaveVirtualBody {
            onSaveVirtualBody(editDraft)
        } else {
            return
        }
        isEditingVirtual = false
        formattedJSONText = nil
        isJSONFormatted = false
        let updated = editDraft
        let ext = normExt
        let lang = language
        let hasPrimary = primaryURL != nil
        loadTask?.cancel()
        loadTask = Task.detached(priority: .userInitiated) {
            let splitLines = updated.isEmpty ? [] : updated.components(separatedBy: .newlines)
            let preview = Self.buildPreviewArtifacts(text: updated, ext: ext, lang: lang, hasPrimaryFile: hasPrimary)
            guard !Task.isCancelled else {
                if let htmlTemp = preview.htmlTemp { try? FileManager.default.removeItem(at: htmlTemp) }
                return
            }
            await MainActor.run {
                self.cleanupTempHTML()
                self.codeText = updated
                self.rawLines = splitLines
                self.svgStatus = preview.svgStatus
                self.cssInspection = preview.cssInspection
                self.tempHTMLPreviewURL = preview.htmlTemp
                self.recomputeFindMatches()
                self.onToast?(TroveL10n.t("code.saved", fallback: "代码片段已保存"), .success)
            }
        }
    }

    private func loadCodeAndPreview() {
        loadTask?.cancel()
        cleanupTempHTML()
        svgStatus = .loading
        cssInspection = .empty
        formattedJSONText = nil
        isJSONFormatted = false
        visibleLineLimit = 2000
        isEditingVirtual = false
        isLoadingCode = true

        let inlineBody = context.payload?.bodyText
        let url = primaryURL
        let ext = normExt
        let lang = language
        let hasPrimary = (url != nil) && (inlineBody == nil || inlineBody?.isEmpty == true)

        loadTask = Task.detached(priority: .userInitiated) {
            let text: String
            if let inlineBody, !inlineBody.isEmpty {
                text = inlineBody
            } else if let url,
                      !ICloudPlatformService.isDataless(path: url.path),
                      let fh = try? FileHandle(forReadingFrom: url)
            {
                defer { try? fh.close() }
                // Bound read to 4 MiB for safety on massive minified/log files
                if let data = try? fh.read(upToCount: 4 * 1024 * 1024) {
                    text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) ?? ""
                } else {
                    text = ""
                }
            } else {
                text = ""
            }

            let splitLines = text.isEmpty ? [] : text.components(separatedBy: .newlines)
            let preview = Self.buildPreviewArtifacts(text: text, ext: ext, lang: lang, hasPrimaryFile: hasPrimary)

            guard !Task.isCancelled else {
                if let htmlTemp = preview.htmlTemp { try? FileManager.default.removeItem(at: htmlTemp) }
                return
            }

            await MainActor.run {
                self.codeText = text
                self.rawLines = splitLines
                self.svgStatus = preview.svgStatus
                self.cssInspection = preview.cssInspection
                self.tempHTMLPreviewURL = preview.htmlTemp
                self.isLoadingCode = false
                self.recomputeFindMatches()
            }
        }
    }

    private func cleanupTempHTML() {
        if let tmp = tempHTMLPreviewURL {
            try? FileManager.default.removeItem(at: tmp)
            tempHTMLPreviewURL = nil
        }
    }
}
