import Compression
import CoreFoundation
import Foundation

/// Metadata for a single validated Central Directory entry in a ZIP / ZIP64 archive.
struct ZipCentralEntry: Equatable, Hashable, Sendable {
    let name: String
    let isDir: Bool
    let uncompressedSize: UInt64
    let compressedSize: UInt64
    let method: UInt16
    let crc32: UInt32
    let localHeaderOffset: UInt64
    let isEncrypted: Bool
    let isSymlink: Bool
}

enum ZipDecoderError: Error, LocalizedError, Sendable {
    case datalessCloudFile
    case cannotOpenFile
    case invalidArchive
    case archiveTooLarge
    case entryNotFound(String)
    case entryIsDirectory(String)
    case entryEncrypted(String)
    case entrySymlink(String)
    case unsupportedMethod(UInt16)
    case entryTooLarge(actual: UInt64, limit: Int)
    case decompressionBomb
    case crcMismatch(expected: UInt32, actual: UInt32)
    case corruptData

    var errorDescription: String? {
        switch self {
        case .datalessCloudFile:
            return TroveL10n.t("zip.err.dataless", fallback: "归档文件尚未从 iCloud 下载到本地")
        case .cannotOpenFile:
            return TroveL10n.t("zip.err.cannot_open", fallback: "无法打开归档文件")
        case .invalidArchive:
            return TroveL10n.t("zip.err.invalid", fallback: "不是有效的 ZIP / ZIP64 归档")
        case .archiveTooLarge:
            return TroveL10n.t("zip.err.too_large", fallback: "归档目录体积或条目数超出安全上限")
        case .entryNotFound(let name):
            return TroveL10n.f("zip.err.not_found", fallback: "未找到条目：%@", name)
        case .entryIsDirectory(let name):
            return TroveL10n.f("zip.err.is_dir", fallback: "目标条目为目录：%@", name)
        case .entryEncrypted(let name):
            return TroveL10n.f("zip.err.encrypted", fallback: "条目已加密，无法只读预览：%@", name)
        case .entrySymlink(let name):
            return TroveL10n.f("zip.err.symlink", fallback: "已拦截符号链接条目：%@", name)
        case .unsupportedMethod(let method):
            return TroveL10n.f("zip.err.unsupported_method", fallback: "不支持的 ZIP 压缩算法（method=%u）", UInt32(method))
        case .entryTooLarge(_, let limit):
            return TroveL10n.f("zip.err.entry_too_large", fallback: "条目体积超出安全上限（%@）", ZipEmbeddedDecoder.formatByteLimit(Int64(limit)))
        case .decompressionBomb:
            return TroveL10n.t("zip.err.bomb", fallback: "触发解压炸弹防护阈值，已中止读取")
        case .crcMismatch:
            return TroveL10n.t("zip.err.crc_mismatch", fallback: "条目 CRC32 校验失败，数据可能已损坏")
        case .corruptData:
            return TroveL10n.t("zip.err.corrupt", fallback: "压缩流已损坏或被截断")
        }
    }
}

/// Reusable, thread-safe read-only handle over a parsed ZIP / ZIP64 Central Directory.
/// Avoids re-opening and re-parsing the Central Directory on every entry preview or page turn.
final class ZipArchiveReader: @unchecked Sendable {
    let url: URL
    let entries: [ZipCentralEntry]
    let totalCentralDirectoryEntries: Int
    let wasTruncated: Bool

    private let lock = NSLock()
    private let fileHandle: FileHandle
    private let fileLength: UInt64
    private let exactLookup: [String: ZipCentralEntry]
    private let lowerLookup: [String: ZipCentralEntry]

    init(url: URL, maxEntries: Int = 50_000, isDataless: ((String) -> Bool)? = nil) throws {
        let path = url.path
        guard !path.isEmpty else { throw ZipDecoderError.cannotOpenFile }
        let datalessCheck = isDataless ?? ZipEmbeddedDecoder.isDatalessPath
        if datalessCheck(path) {
            throw ZipDecoderError.datalessCloudFile
        }
        guard FileManager.default.fileExists(atPath: path),
              let fh = try? FileHandle(forReadingFrom: url)
        else {
            throw ZipDecoderError.cannotOpenFile
        }

        do {
            let parsed = try ZipEmbeddedDecoder.readCentralDirectoryDetailed(
                from: fh,
                maxEntries: min(max(1, maxEntries), ZipEmbeddedDecoder.maxZipEntries)
            )
            self.url = url
            self.fileHandle = fh
            self.fileLength = parsed.fileLength
            self.entries = parsed.entries
            self.totalCentralDirectoryEntries = parsed.totalEntries
            self.wasTruncated = parsed.truncated

            var exact: [String: ZipCentralEntry] = [:]
            var lower: [String: ZipCentralEntry] = [:]
            exact.reserveCapacity(parsed.entries.count)
            lower.reserveCapacity(parsed.entries.count)
            for e in parsed.entries {
                if exact[e.name] == nil {
                    exact[e.name] = e
                }
                let lk = e.name.lowercased()
                if lower[lk] == nil {
                    lower[lk] = e
                }
            }
            self.exactLookup = exact
            self.lowerLookup = lower
        } catch {
            try? fh.close()
            throw error
        }
    }

    deinit {
        try? fileHandle.close()
    }

    func entry(named rawName: String) -> ZipCentralEntry? {
        guard let clean = ZipEmbeddedDecoder.normalizeSafeZipPath(rawName)?.name else { return nil }
        return exactLookup[clean] ?? lowerLookup[clean.lowercased()]
    }

    func extract(_ entry: ZipCentralEntry, maxBytes: Int = 32 * 1024 * 1024) throws -> Data {
        try lock.withLock {
            try ZipEmbeddedDecoder.extractCentralEntry(
                entry,
                from: fileHandle,
                fileLength: fileLength,
                maxBytes: maxBytes
            )
        }
    }

    func extract(named rawName: String, maxBytes: Int = 32 * 1024 * 1024) throws -> Data {
        guard let hit = entry(named: rawName) else {
            throw ZipDecoderError.entryNotFound(rawName)
        }
        return try extract(hit, maxBytes: maxBytes)
    }
}

typealias _TopLevelZipCentralEntry = ZipCentralEntry
typealias _TopLevelZipArchiveReader = ZipArchiveReader

/// Pure-Swift, zero-third-party read-only ZIP / ZIP64 container decoder backed by Apple `Compression`
/// (`COMPRESSION_ZLIB`).
///
/// Single Swift ZIP SSoT mirroring Rust `trove-core/src/zip_probe.rs` fail-closed security invariants:
/// - Zip-slip guard: rejects `..`, `.`, leading `/`, `\`, Windows drive prefixes (`C:`), NUL & control bytes
/// - Symlink guard: detects & blocks Unix POSIX `S_IFLNK` (`0o120000`) entries on extraction
/// - Encrypted entry guard: detects & blocks entries with general-purpose encryption bit (`0x0001`)
/// - Four-tier decompression-bomb circuit breakers:
///   1) Entry count `<= 65,536`
///   2) Central Directory size `<= 16 MiB`
///   3) Single extracted payload capped to `maxBytes` (streaming hard cap)
///   4) Real-time streaming inflation ratio `out / in <= 100` once `out > 4 MiB`
/// - Pure-Swift IEEE 802.3 CRC32 verification on every extracted payload
/// - Multi-encoding filename decoding (UTF-8, Shift-JIS, GB18030/GBK, CP437, ISO-Latin-1)
enum ZipEmbeddedDecoder {
    typealias ZipCentralEntry = _TopLevelZipCentralEntry
    typealias ZipArchiveReader = _TopLevelZipArchiveReader

    static let maxZipEntries: Int = 65_536
    static let maxCentralDirectoryBytes: UInt64 = 16 * 1024 * 1024
    static let maxPreviewBytes: Int = 16 * 1024 * 1024
    static let maxExtractBytes: Int = 64 * 1024 * 1024
    static let maxDecompressionRatio: UInt64 = 100
    static let ratioCheckMinBytes: UInt64 = 4 * 1024 * 1024

    private static let localHeaderSig: UInt32 = 0x0403_4B50
    private static let cdHeaderSig: UInt32 = 0x0201_4B50
    private static let eocdSig: UInt32 = 0x0605_4B50
    private static let zip64EocdSig: UInt32 = 0x0606_4B50
    private static let zip64EocdLocSig: UInt32 = 0x0706_4B50
    private static let zip64ExtraId: UInt16 = 0x0001

    struct ZipEntryInfo: Equatable, Hashable, Sendable {
        let name: String
        let isDirectory: Bool
        let method: UInt16
        let flags: UInt16
        let crc32: UInt32
        let compressedSize: UInt64
        let uncompressedSize: UInt64
        let localHeaderOffset: UInt64

        var isEncrypted: Bool { (flags & 0x0001) != 0 }
    }

    struct ParsedCentralDirectory: Sendable {
        let entries: [ZipCentralEntry]
        let totalEntries: Int
        let truncated: Bool
        let fileLength: UInt64
    }

    // MARK: - Decoupled Platform Hooks (Zero ICloudPlatformService / TroveFormat Coupling)

    private static let sfDatalessFlag: UInt32 = 0x4000_0000

    /// Injectable dataless-path predicate (defaults to `< 1 µs` POSIX `lstat` + `.icloud` sibling check).
    nonisolated(unsafe) static var isDatalessPath: (String) -> Bool = defaultIsDatalessPath

    static func defaultIsDatalessPath(_ path: String) -> Bool {
        guard !path.isEmpty else { return false }
        var st = stat()
        if lstat(path, &st) == 0 {
            return (st.st_flags & sfDatalessFlag) != 0
        }
        let url = URL(fileURLWithPath: path)
        let name = url.lastPathComponent
        let placeholder = (name.hasPrefix(".") && name.hasSuffix(".icloud"))
            ? url
            : url.deletingLastPathComponent().appendingPathComponent(".\(name).icloud")
        var phSt = stat()
        return lstat(placeholder.path, &phSt) == 0
    }

    static func formatByteLimit(_ bytes: Int64) -> String {
        guard bytes > 0 else { return "0 B" }
        if bytes < 1_000 { return "\(bytes) B" }
        if bytes < 999_500 {
            let kb = Double(bytes) / 1_000.0
            return kb < 9.95 ? String(format: "%.1f KB", kb) : String(format: "%.0f KB", kb)
        }
        if bytes < 999_500_000 {
            let mb = Double(bytes) / 1_000_000.0
            return mb < 99.95 ? String(format: "%.1f MB", mb) : String(format: "%.0f MB", mb)
        }
        let gb = Double(bytes) / 1_000_000_000.0
        return gb < 9.995 ? String(format: "%.2f GB", gb) : String(format: "%.1f GB", gb)
    }

    // MARK: - Pure-Swift IEEE 802.3 CRC32 (Zero Extra Linker Flags)

    private static let crc32Table: [UInt32] = {
        var table = [UInt32](repeating: 0, count: 256)
        for i in 0..<256 {
            var c = UInt32(i)
            for _ in 0..<8 {
                if (c & 1) != 0 {
                    c = 0xEDB8_8320 ^ (c >> 1)
                } else {
                    c >>= 1
                }
            }
            table[i] = c
        }
        return table
    }()

    static func computeCRC32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            let count = raw.count
            for i in 0..<count {
                let idx = Int((crc ^ UInt32(base[i])) & 0xFF)
                crc = crc32Table[idx] ^ (crc >> 8)
            }
        }
        return crc ^ 0xFFFF_FFFF
    }

    // MARK: - Fail-Closed Path, Encoding & Attribute Sanitizers

    static func normalizeSafeZipPath(_ raw: String) -> (name: String, isDir: Bool)? {
        guard !raw.isEmpty else { return nil }
        for b in raw.utf8 {
            if b < 0x20 || b == 0x7F { return nil }
        }
        if raw.contains("\\") || raw.hasPrefix("/") {
            return nil
        }
        let isDir = raw.hasSuffix("/")
        var trimmed = raw
        while trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        guard !trimmed.isEmpty else { return nil }

        var parts: [Substring] = []
        for seg in trimmed.split(separator: "/", omittingEmptySubsequences: false) {
            if seg.isEmpty || seg == "." || seg == ".." {
                return nil
            }
            if parts.isEmpty && seg.count >= 2 {
                let secondIdx = seg.index(after: seg.startIndex)
                if seg[secondIdx] == ":" {
                    return nil
                }
            }
            parts.append(seg)
        }
        return (parts.joined(separator: "/"), isDir)
    }

    private static func isUnixSymlink(versionMadeBy: UInt16, externalAttrs: UInt32) -> Bool {
        let hostOS = UInt8((versionMadeBy >> 8) & 0xFF)
        let unixMode = (externalAttrs >> 16) & 0o170000
        return (hostOS == 3 || hostOS == 19 || unixMode != 0) && unixMode == 0o120000
    }

    private static let gbkStringEncoding: String.Encoding = {
        let cfEnc = CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
        return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cfEnc))
    }()

    private static let big5StringEncoding: String.Encoding = {
        let cfEnc = CFStringEncoding(CFStringEncodings.big5.rawValue)
        return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cfEnc))
    }()

    private static let cp437StringEncoding: String.Encoding = {
        let cfEnc = CFStringEncoding(CFStringEncodings.dosLatinUS.rawValue)
        return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cfEnc))
    }()

    /// Decodes ZIP entry filenames with UTF-8 priority and Shift-JIS / GB18030 / Big5 / CP437 / ISO-Latin-1 fallback.
    private static func decodeZipEntryName(_ data: Data, flags: UInt16) -> String? {
        guard !data.isEmpty else { return nil }
        // Reject raw NUL bytes early before string decoding
        if data.contains(0) { return nil }

        // Always try strict UTF-8 first (bit 11 = EFS UTF-8, plus tools that omit bit 11)
        if let utf8 = String(data: data, encoding: .utf8) {
            return utf8
        }
        if (flags & 0x0800) != 0 {
            // Bit 11 explicitly claimed UTF-8, yet bytes were invalid -> fall back safely
            return String(data: data, encoding: .isoLatin1)
        }

        // Use Apple Foundation's encoding detector across common legacy comic/archive encodings
        var converted: NSString? = nil
        let suggested: [UInt] = [
            String.Encoding.shiftJIS.rawValue,
            gbkStringEncoding.rawValue,
            big5StringEncoding.rawValue,
            cp437StringEncoding.rawValue,
            String.Encoding.isoLatin1.rawValue,
        ]
        let detected = NSString.stringEncoding(
            for: data,
            encodingOptions: [
                .suggestedEncodingsKey: suggested,
                .allowLossyKey: false,
            ],
            convertedString: &converted,
            usedLossyConversion: nil
        )
        if detected != 0, let s = converted as String?, !s.isEmpty {
            return s
        }

        if let sjis = String(data: data, encoding: .shiftJIS) { return sjis }
        if let gbk = String(data: data, encoding: gbkStringEncoding) { return gbk }
        if let cp437 = String(data: data, encoding: cp437StringEncoding) { return cp437 }
        return String(data: data, encoding: .isoLatin1)
    }

    /// Lightweight magic-byte check: returns true if the file starts with a ZIP Local Header / Empty EOCD / Spanned signature.
    static func hasZipMagic(url: URL) -> Bool {
        let path = url.path
        guard !path.isEmpty,
              !ZipEmbeddedDecoder.isDatalessPath(path),
              let fh = try? FileHandle(forReadingFrom: url)
        else { return false }
        defer { try? fh.close() }
        guard let head = try? fh.read(upToCount: 4), head.count == 4 else { return false }
        let sig = readLE32(head, at: 0)
        return sig == localHeaderSig || sig == eocdSig || sig == 0x0807_4B50
    }

    // MARK: - New Throwing Public APIs (Single Swift ZIP SSoT)

    /// Lists validated Central Directory entries from a ZIP / ZIP64 archive on disk.
    static func listEntries(url: URL, maxEntries: Int = 50_000) throws -> [ZipCentralEntry] {
        let path = url.path
        guard !path.isEmpty else { throw ZipDecoderError.cannotOpenFile }
        if ZipEmbeddedDecoder.isDatalessPath(path) {
            throw ZipDecoderError.datalessCloudFile
        }
        guard FileManager.default.fileExists(atPath: path),
              let fh = try? FileHandle(forReadingFrom: url)
        else {
            throw ZipDecoderError.cannotOpenFile
        }
        defer { try? fh.close() }
        let parsed = try readCentralDirectoryDetailed(
            from: fh,
            maxEntries: min(max(1, maxEntries), maxZipEntries)
        )
        return parsed.entries
    }

    /// Extracts a single `ZipCentralEntry` payload with streaming bomb guards and CRC32 verification.
    static func extractEntry(
        url: URL,
        entry: ZipCentralEntry,
        maxBytes: Int = 32 * 1024 * 1024
    ) throws -> Data {
        let path = url.path
        guard !path.isEmpty else { throw ZipDecoderError.cannotOpenFile }
        if ZipEmbeddedDecoder.isDatalessPath(path) {
            throw ZipDecoderError.datalessCloudFile
        }
        guard FileManager.default.fileExists(atPath: path),
              let fh = try? FileHandle(forReadingFrom: url)
        else {
            throw ZipDecoderError.cannotOpenFile
        }
        defer { try? fh.close() }
        let fileLen = (try? fh.seekToEnd()) ?? 0
        return try extractCentralEntry(entry, from: fh, fileLength: fileLen, maxBytes: maxBytes)
    }

    // MARK: - Backward-Compatible Central Directory Reader APIs

    /// Lists validated safe entries from a ZIP / ZIP64 archive on disk without reading compressed payloads.
    static func listEntries(atPath path: String, maxEntries: Int = maxZipEntries) -> [ZipEntryInfo] {
        guard !path.isEmpty,
              !ZipEmbeddedDecoder.isDatalessPath(path),
              FileManager.default.fileExists(atPath: path),
              let fh = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path))
        else { return [] }
        defer { try? fh.close() }
        return readCentralDirectory(from: fh, maxEntries: min(max(1, maxEntries), maxZipEntries)) ?? []
    }

    /// Extracts a single validated entry payload by exact or normalized name under streaming bomb guards.
    static func extractEntryData(
        atPath path: String,
        entryName: String,
        maxBytes: Int = maxPreviewBytes
    ) -> Data? {
        guard !path.isEmpty,
              !entryName.isEmpty,
              maxBytes > 0,
              !ZipEmbeddedDecoder.isDatalessPath(path),
              let safeWanted = normalizeSafeZipPath(entryName)?.name,
              let fh = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path))
        else { return nil }
        defer { try? fh.close() }

        guard let entries = readCentralDirectory(from: fh, maxEntries: maxZipEntries) else {
            return nil
        }
        guard let target = entries.first(where: { !$0.isDirectory && $0.name == safeWanted })
            ?? entries.first(where: { !$0.isDirectory && $0.name.caseInsensitiveCompare(safeWanted) == .orderedSame })
        else {
            return nil
        }
        return extractEntry(target, from: fh, maxBytes: min(maxBytes, maxPreviewBytes))
    }

    // MARK: - Specialized Embedded Cover Extractors (Procreate / Sketch / Fig / KRA / Brushset / CBZ / EPUB / Office)

    private static let rasterCoverExts: Set<String> = [
        "png", "jpg", "jpeg", "webp", "heic", "heif", "avif", "tif", "tiff", "bmp", "gif",
    ]

    /// Returns natural-sorted valid image entry paths inside a `.cbz` comic archive.
    static func listCBZImageEntries(atPath path: String) -> [String] {
        let entries = listEntries(atPath: path)
        return sortedImageEntries(from: entries).map(\.name)
    }

    /// Extracts a specific page image (0-based natural order) from a `.cbz` archive.
    static func extractCBZPageData(
        atPath path: String,
        pageIndex: Int,
        maxBytes: Int = maxPreviewBytes
    ) -> Data? {
        guard pageIndex >= 0,
              !path.isEmpty,
              !ZipEmbeddedDecoder.isDatalessPath(path),
              let fh = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path))
        else { return nil }
        defer { try? fh.close() }
        guard let entries = readCentralDirectory(from: fh, maxEntries: maxZipEntries) else { return nil }
        let pages = sortedImageEntries(from: entries)
        guard pageIndex < pages.count else { return nil }
        return extractEntry(pages[pageIndex], from: fh, maxBytes: min(maxBytes, maxPreviewBytes))
    }

    /// Extracts the preferred embedded cover image bytes for ZIP-packaged creative formats
    /// (`.procreate`, `.sketch`, `.fig`, `.kra`, `.brushset`, `.cbz`, `.epub`, `.docx`, `.pptx`, `.xlsx`, `.lottie`).
    static func extractPreferredCoverData(
        atPath path: String,
        ext: String? = nil,
        maxBytes: Int = maxPreviewBytes
    ) -> Data? {
        guard !path.isEmpty,
              !ZipEmbeddedDecoder.isDatalessPath(path),
              let fh = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path))
        else { return nil }
        defer { try? fh.close() }

        guard let entries = readCentralDirectory(from: fh, maxEntries: maxZipEntries), !entries.isEmpty else {
            return nil
        }

        let normExt = (ext ?? URL(fileURLWithPath: path).pathExtension)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
        let cappedMax = min(maxBytes, maxPreviewBytes)

        func firstMatching(_ names: [String]) -> ZipEntryInfo? {
            for candidate in names {
                if let hit = entries.first(where: { !$0.isDirectory && $0.name.caseInsensitiveCompare(candidate) == .orderedSame }) {
                    return hit
                }
            }
            return nil
        }

        switch normExt {
        case "procreate":
            if let hit = firstMatching(["QuickLook/Thumbnail.png", "QuickLook/Thumbnail.jpg", "thumbnail.png"]) {
                return extractEntry(hit, from: fh, maxBytes: cappedMax)
            }

        case "sketch":
            if let hit = firstMatching(["previews/preview.png", "previews/preview.jpg", "preview.png"]) {
                return extractEntry(hit, from: fh, maxBytes: cappedMax)
            }
            if let hit = entries.first(where: { !$0.isDirectory && $0.name.lowercased().hasPrefix("previews/") && isRasterEntry($0) }) {
                return extractEntry(hit, from: fh, maxBytes: cappedMax)
            }

        case "fig":
            if let hit = firstMatching(["thumbnail.png", "thumbnail.jpg", "canvas.png", "preview.png"]) {
                return extractEntry(hit, from: fh, maxBytes: cappedMax)
            }

        case "kra":
            if let hit = firstMatching(["mergedimage.png", "preview.png"]) {
                return extractEntry(hit, from: fh, maxBytes: cappedMax)
            }

        case "brushset":
            if let hit = firstMatching(["QuickLook/Thumbnail.png", "thumbnail.png", "preview.png"]) {
                return extractEntry(hit, from: fh, maxBytes: cappedMax)
            }
            if let hit = entries.first(where: {
                !$0.isDirectory && isRasterEntry($0) && (
                    $0.name.lowercased().hasSuffix("/quicklook/thumbnail.png")
                    || $0.name.lowercased().hasSuffix("/shape.png")
                    || $0.name.lowercased().hasSuffix("/grain.png")
                )
            }) {
                return extractEntry(hit, from: fh, maxBytes: cappedMax)
            }

        case "cbz":
            let pages = sortedImageEntries(from: entries)
            if let first = pages.first {
                return extractEntry(first, from: fh, maxBytes: cappedMax)
            }

        case "epub":
            if let coverEntry = resolveEPUBCoverEntry(entries: entries, fh: fh) {
                return extractEntry(coverEntry, from: fh, maxBytes: cappedMax)
            }

        case "docx", "pptx", "xlsx":
            if let hit = firstMatching([
                "docProps/thumbnail.jpeg",
                "docProps/thumbnail.jpg",
                "docProps/thumbnail.png",
            ]) {
                return extractEntry(hit, from: fh, maxBytes: cappedMax)
            }

        case "lottie":
            if let hit = entries.first(where: {
                !$0.isDirectory && isRasterEntry($0) && (
                    $0.name.lowercased().hasPrefix("previews/") || $0.name.lowercased().hasPrefix("images/")
                )
            }) {
                return extractEntry(hit, from: fh, maxBytes: cappedMax)
            }

        default:
            if let hit = firstMatching(["QuickLook/Thumbnail.png", "previews/preview.png", "thumbnail.png", "cover.jpg", "cover.png"]) {
                return extractEntry(hit, from: fh, maxBytes: cappedMax)
            }
        }
        return nil
    }

    /// Extracts up to `limit` sub-brush thumbnail payloads from a `.brushset` archive for contact-grid baking.
    static func extractBrushsetThumbnails(atPath path: String, limit: Int = 4) -> [Data] {
        guard limit > 0,
              !path.isEmpty,
              !ZipEmbeddedDecoder.isDatalessPath(path),
              let fh = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path))
        else { return [] }
        defer { try? fh.close() }
        guard let entries = readCentralDirectory(from: fh, maxEntries: maxZipEntries) else { return [] }

        let preferred = entries.filter {
            !$0.isDirectory && isRasterEntry($0) && (
                $0.name.lowercased().hasSuffix("quicklook/thumbnail.png")
                || $0.name.lowercased().hasSuffix("shape.png")
            )
        }
        let pool = preferred.isEmpty ? sortedImageEntries(from: entries) : preferred
        var out: [Data] = []
        out.reserveCapacity(min(limit, pool.count))
        for entry in pool.prefix(limit) {
            if let data = extractEntry(entry, from: fh, maxBytes: 4 * 1024 * 1024) {
                out.append(data)
            }
        }
        return out
    }

    // MARK: - EPUB Cover Resolution (container.xml -> OPF -> Cover Item)

    private static func resolveEPUBCoverEntry(entries: [ZipEntryInfo], fh: FileHandle) -> ZipEntryInfo? {
        func findEntry(_ targetPath: String) -> ZipEntryInfo? {
            guard let clean = normalizeSafeZipPath(targetPath)?.name else { return nil }
            return entries.first(where: { !$0.isDirectory && $0.name == clean })
                ?? entries.first(where: { !$0.isDirectory && $0.name.caseInsensitiveCompare(clean) == .orderedSame })
        }

        if let containerEntry = findEntry("META-INF/container.xml"),
           let containerData = extractEntry(containerEntry, from: fh, maxBytes: 256 * 1024),
           let containerXML = String(data: containerData, encoding: .utf8),
           let opfPath = firstRegexCapture(in: containerXML, pattern: "full-path\\s*=\\s*[\"']([^\"']+)[\"']"),
           let opfEntry = findEntry(opfPath),
           let opfData = extractEntry(opfEntry, from: fh, maxBytes: 2 * 1024 * 1024),
           let opfXML = String(data: opfData, encoding: .utf8)
        {
            let opfDir: String = {
                if let slash = opfEntry.name.lastIndex(of: "/") {
                    return String(opfEntry.name[..<slash])
                }
                return ""
            }()

            func resolveRelative(_ href: String) -> ZipEntryInfo? {
                let decoded = href.removingPercentEncoding ?? href
                let combined = opfDir.isEmpty ? decoded : "\(opfDir)/\(decoded)"
                return findEntry(combined) ?? findEntry(decoded)
            }

            if let href = extractOPFCoverHref(from: opfXML) {
                if let hit = resolveRelative(href) {
                    return hit
                }
            }
        }

        let images = sortedImageEntries(from: entries)
        if let namedCover = images.first(where: { $0.name.lowercased().contains("cover") }) {
            return namedCover
        }
        return images.first
    }

    private static func extractOPFCoverHref(from opfXML: String) -> String? {
        if let itemRe = try? NSRegularExpression(pattern: "<item\\b[^>]+>", options: [.caseInsensitive]) {
            let ns = opfXML as NSString
            let matches = itemRe.matches(in: opfXML, range: NSRange(location: 0, length: ns.length))
            var coverMetaId: String? = nil

            if let metaRe = try? NSRegularExpression(pattern: "<meta\\b[^>]+>", options: [.caseInsensitive]) {
                for m in metaRe.matches(in: opfXML, range: NSRange(location: 0, length: ns.length)) {
                    let tag = ns.substring(with: m.range)
                    if tag.range(of: "name\\s*=\\s*[\"']cover[\"']", options: [.regularExpression, .caseInsensitive]) != nil,
                       let content = firstRegexCapture(in: tag, pattern: "content\\s*=\\s*[\"']([^\"']+)[\"']")
                    {
                        coverMetaId = content
                        break
                    }
                }
            }

            for m in matches {
                let tag = ns.substring(with: m.range)
                if tag.range(of: "properties\\s*=\\s*[\"'][^\"']*\\bcover-image\\b", options: [.regularExpression, .caseInsensitive]) != nil,
                   let href = firstRegexCapture(in: tag, pattern: "href\\s*=\\s*[\"']([^\"']+)[\"']")
                {
                    return href
                }
            }
            if let cid = coverMetaId {
                for m in matches {
                    let tag = ns.substring(with: m.range)
                    if let idVal = firstRegexCapture(in: tag, pattern: "\\bid\\s*=\\s*[\"']([^\"']+)[\"']"),
                       idVal == cid,
                       let href = firstRegexCapture(in: tag, pattern: "href\\s*=\\s*[\"']([^\"']+)[\"']")
                    {
                        return href
                    }
                }
            }
        }
        return nil
    }

    private static func firstRegexCapture(in text: String, pattern: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
        let ns = text as NSString
        guard let m = re.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)),
              m.numberOfRanges > 1
        else { return nil }
        return ns.substring(with: m.range(at: 1))
    }

    private static func isRasterEntry(_ entry: ZipEntryInfo) -> Bool {
        guard !entry.isDirectory, !entry.isEncrypted else { return false }
        let lower = entry.name.lowercased()
        if lower.hasPrefix("__macosx/") { return false }
        let base = URL(fileURLWithPath: lower).lastPathComponent
        if base.hasPrefix("._") || base.hasPrefix(".") { return false }
        let ext = URL(fileURLWithPath: lower).pathExtension
        return rasterCoverExts.contains(ext)
    }

    private static func sortedImageEntries(from entries: [ZipEntryInfo]) -> [ZipEntryInfo] {
        entries
            .filter(isRasterEntry)
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    // MARK: - Low-Level ZIP / ZIP64 Parser & Streaming Decompression

    fileprivate static func readCentralDirectoryDetailed(
        from fh: FileHandle,
        maxEntries: Int
    ) throws -> ParsedCentralDirectory {
        guard let fileLen = try? fh.seekToEnd(), fileLen >= 22 else {
            throw ZipDecoderError.invalidArchive
        }

        let tailLen = Int(min(fileLen, 65_557))
        let tailStart = fileLen - UInt64(tailLen)
        try fh.seek(toOffset: tailStart)
        guard let tail = try fh.read(upToCount: tailLen), tail.count == tailLen else {
            throw ZipDecoderError.invalidArchive
        }

        var eocdRel: Int? = nil
        var i = tail.count - 22
        while i >= 0 {
            if tail[i] == 0x50 && tail[i + 1] == 0x4B && tail[i + 2] == 0x05 && tail[i + 3] == 0x06 {
                let commentLen = Int(readLE16(tail, at: i + 20))
                if i + 22 + commentLen == tail.count {
                    eocdRel = i
                    break
                }
            }
            i -= 1
        }
        guard let eocdPos = eocdRel else { throw ZipDecoderError.invalidArchive }
        let eocdAbs = tailStart + UInt64(eocdPos)
        guard readLE32(tail, at: eocdPos) == eocdSig else { throw ZipDecoderError.invalidArchive }

        var totalEntries = UInt64(readLE16(tail, at: eocdPos + 10))
        var cdSize = UInt64(readLE32(tail, at: eocdPos + 12))
        var cdOffset = UInt64(readLE32(tail, at: eocdPos + 16))

        // ZIP64 EOCD Locator immediately before EOCD (20 bytes)
        let needZip64 = (totalEntries == 0xFFFF) || (cdSize == 0xFFFF_FFFF) || (cdOffset == 0xFFFF_FFFF)
        if eocdAbs >= 20 {
            try fh.seek(toOffset: eocdAbs - 20)
            if let loc = try fh.read(upToCount: 20), loc.count == 20, readLE32(loc, at: 0) == zip64EocdLocSig {
                let z64Off = readLE64(loc, at: 8)
                let (endZ64, z64Ovf) = z64Off.addingReportingOverflow(56)
                if !z64Ovf && endZ64 <= fileLen {
                    try fh.seek(toOffset: z64Off)
                    if let z64 = try fh.read(upToCount: 56), z64.count == 56, readLE32(z64, at: 0) == zip64EocdSig {
                        totalEntries = readLE64(z64, at: 32)
                        cdSize = readLE64(z64, at: 40)
                        cdOffset = readLE64(z64, at: 48)
                    } else if needZip64 {
                        throw ZipDecoderError.invalidArchive
                    }
                } else if needZip64 {
                    throw ZipDecoderError.invalidArchive
                }
            } else if needZip64 {
                throw ZipDecoderError.invalidArchive
            }
        } else if needZip64 {
            throw ZipDecoderError.invalidArchive
        }

        guard totalEntries <= UInt64(maxZipEntries),
              cdSize <= maxCentralDirectoryBytes
        else {
            throw ZipDecoderError.archiveTooLarge
        }

        let (cdEnd, cdOvf) = cdOffset.addingReportingOverflow(cdSize)
        guard !cdOvf, cdEnd <= fileLen else {
            throw ZipDecoderError.invalidArchive
        }

        if cdSize == 0 {
            return ParsedCentralDirectory(entries: [], totalEntries: 0, truncated: false, fileLength: fileLen)
        }

        try fh.seek(toOffset: cdOffset)
        guard let cdData = try fh.read(upToCount: Int(cdSize)), cdData.count == Int(cdSize) else {
            throw ZipDecoderError.invalidArchive
        }

        var out: [ZipCentralEntry] = []
        let cap = min(Int(totalEntries), maxEntries)
        out.reserveCapacity(min(cap, 2048))

        var cursor = 0
        let cdLimit = cdData.count
        var safeCount = 0
        var truncated = false

        while cursor + 46 <= cdLimit {
            guard readLE32(cdData, at: cursor) == cdHeaderSig else { break }
            let versionMadeBy = readLE16(cdData, at: cursor + 4)
            let flags = readLE16(cdData, at: cursor + 8)
            let method = readLE16(cdData, at: cursor + 10)
            let crc32 = readLE32(cdData, at: cursor + 16)
            var compSize = UInt64(readLE32(cdData, at: cursor + 20))
            var uncompSize = UInt64(readLE32(cdData, at: cursor + 24))
            let nameLen = Int(readLE16(cdData, at: cursor + 28))
            let extraLen = Int(readLE16(cdData, at: cursor + 30))
            let commentLen = Int(readLE16(cdData, at: cursor + 32))
            let extAttrs = readLE32(cdData, at: cursor + 38)
            var localOff = UInt64(readLE32(cdData, at: cursor + 42))

            let nameStart = cursor + 46
            let extraStart = nameStart + nameLen
            let nextCursor = extraStart + extraLen + commentLen
            guard nextCursor <= cdLimit else { break }
            cursor = nextCursor

            let isSymlink = isUnixSymlink(versionMadeBy: versionMadeBy, externalAttrs: extAttrs)
            let isEncrypted = (flags & 0x0001) != 0

            if extraLen >= 4 && (uncompSize == 0xFFFF_FFFF || compSize == 0xFFFF_FFFF || localOff == 0xFFFF_FFFF) {
                parseZip64Extra(
                    cdData,
                    extraRange: extraStart..<(extraStart + extraLen),
                    uncompSize: &uncompSize,
                    compSize: &compSize,
                    localOff: &localOff
                )
            }

            let nameData = cdData.subdata(in: nameStart..<(nameStart + nameLen))
            guard let rawName = decodeZipEntryName(nameData, flags: flags),
                  let (cleanName, isDir) = normalizeSafeZipPath(rawName)
            else { continue }

            safeCount += 1
            if out.count < cap {
                out.append(ZipCentralEntry(
                    name: cleanName,
                    isDir: isDir,
                    uncompressedSize: uncompSize,
                    compressedSize: compSize,
                    method: method,
                    crc32: crc32,
                    localHeaderOffset: localOff,
                    isEncrypted: isEncrypted,
                    isSymlink: isSymlink
                ))
            } else {
                truncated = true
            }
        }

        return ParsedCentralDirectory(
            entries: out,
            totalEntries: max(safeCount, Int(totalEntries)),
            truncated: truncated || Int(totalEntries) > cap,
            fileLength: fileLen
        )
    }

    private static func readCentralDirectory(from fh: FileHandle, maxEntries: Int) -> [ZipEntryInfo]? {
        guard let parsed = try? readCentralDirectoryDetailed(from: fh, maxEntries: maxEntries) else {
            return nil
        }
        return parsed.entries.compactMap { e in
            guard !e.isSymlink else { return nil }
            return ZipEntryInfo(
                name: e.name,
                isDirectory: e.isDir,
                method: e.method,
                flags: e.isEncrypted ? 0x0001 : 0,
                crc32: e.crc32,
                compressedSize: e.compressedSize,
                uncompressedSize: e.uncompressedSize,
                localHeaderOffset: e.localHeaderOffset
            )
        }
    }

    private static func parseZip64Extra(
        _ data: Data,
        extraRange: Range<Int>,
        uncompSize: inout UInt64,
        compSize: inout UInt64,
        localOff: inout UInt64
    ) {
        var pos = extraRange.lowerBound
        while pos + 4 <= extraRange.upperBound {
            let headerId = readLE16(data, at: pos)
            let fieldSize = Int(readLE16(data, at: pos + 2))
            let valStart = pos + 4
            let valEnd = valStart + fieldSize
            guard valEnd <= extraRange.upperBound else { break }
            if headerId == zip64ExtraId {
                var p = valStart
                if uncompSize == 0xFFFF_FFFF && p + 8 <= valEnd {
                    uncompSize = readLE64(data, at: p)
                    p += 8
                }
                if compSize == 0xFFFF_FFFF && p + 8 <= valEnd {
                    compSize = readLE64(data, at: p)
                    p += 8
                }
                if localOff == 0xFFFF_FFFF && p + 8 <= valEnd {
                    localOff = readLE64(data, at: p)
                }
                return
            }
            pos = valEnd
        }
    }

    fileprivate static func extractCentralEntry(
        _ entry: ZipCentralEntry,
        from fh: FileHandle,
        fileLength: UInt64,
        maxBytes: Int
    ) throws -> Data {
        if entry.isDir { throw ZipDecoderError.entryIsDirectory(entry.name) }
        if entry.isSymlink { throw ZipDecoderError.entrySymlink(entry.name) }
        if entry.isEncrypted { throw ZipDecoderError.entryEncrypted(entry.name) }
        guard entry.method == 0 || entry.method == 8 else {
            throw ZipDecoderError.unsupportedMethod(entry.method)
        }
        let cappedLimit = max(1, min(maxBytes, maxExtractBytes))
        if entry.uncompressedSize > UInt64(cappedLimit) {
            throw ZipDecoderError.entryTooLarge(actual: entry.uncompressedSize, limit: cappedLimit)
        }
        if entry.compressedSize > UInt64(cappedLimit) + 65_536 {
            throw ZipDecoderError.entryTooLarge(actual: entry.compressedSize, limit: cappedLimit)
        }

        // Pre-flight ratio check on declared sizes
        if entry.uncompressedSize > ratioCheckMinBytes && entry.compressedSize > 0 {
            if (entry.uncompressedSize / entry.compressedSize) > maxDecompressionRatio {
                throw ZipDecoderError.decompressionBomb
            }
        }

        let (lhEnd, lhOvf) = entry.localHeaderOffset.addingReportingOverflow(30)
        guard !lhOvf, lhEnd <= fileLength else { throw ZipDecoderError.invalidArchive }
        try fh.seek(toOffset: entry.localHeaderOffset)
        guard let lh = try fh.read(upToCount: 30), lh.count == 30,
              readLE32(lh, at: 0) == localHeaderSig
        else {
            throw ZipDecoderError.invalidArchive
        }

        let lNameLen = UInt64(readLE16(lh, at: 26))
        let lExtraLen = UInt64(readLE16(lh, at: 28))
        let payloadStart = entry.localHeaderOffset + 30 + lNameLen + lExtraLen
        let (payloadEnd, ovf) = payloadStart.addingReportingOverflow(entry.compressedSize)
        guard !ovf, payloadEnd <= fileLength else { throw ZipDecoderError.invalidArchive }

        if entry.method == 0 {
            if entry.compressedSize == 0 {
                if entry.crc32 != 0 {
                    throw ZipDecoderError.crcMismatch(expected: entry.crc32, actual: 0)
                }
                return Data()
            }
            guard entry.compressedSize <= UInt64(cappedLimit) else {
                throw ZipDecoderError.entryTooLarge(actual: entry.compressedSize, limit: cappedLimit)
            }
            try fh.seek(toOffset: payloadStart)
            guard let raw = try fh.read(upToCount: Int(entry.compressedSize)),
                  UInt64(raw.count) == entry.compressedSize
            else {
                throw ZipDecoderError.corruptData
            }
            let actualCRC = computeCRC32(raw)
            if actualCRC != entry.crc32 {
                throw ZipDecoderError.crcMismatch(expected: entry.crc32, actual: actualCRC)
            }
            return raw
        }

        // DEFLATE (method 8) with real-time streaming decompression-bomb circuit breaker + CRC32 check
        if entry.compressedSize == 0 {
            throw ZipDecoderError.corruptData
        }
        try fh.seek(toOffset: payloadStart)
        guard let compData = try fh.read(upToCount: Int(entry.compressedSize)),
              UInt64(compData.count) == entry.compressedSize
        else {
            throw ZipDecoderError.corruptData
        }
        let inflated = try inflateDeflateStreamingSafeThrowing(compData, maxBytes: cappedLimit)
        let actualCRC = computeCRC32(inflated)
        if actualCRC != entry.crc32 {
            throw ZipDecoderError.crcMismatch(expected: entry.crc32, actual: actualCRC)
        }
        return inflated
    }

    private static func extractEntry(_ entry: ZipEntryInfo, from fh: FileHandle, maxBytes: Int) -> Data? {
        let central = ZipCentralEntry(
            name: entry.name,
            isDir: entry.isDirectory,
            uncompressedSize: entry.uncompressedSize,
            compressedSize: entry.compressedSize,
            method: entry.method,
            crc32: entry.crc32,
            localHeaderOffset: entry.localHeaderOffset,
            isEncrypted: entry.isEncrypted,
            isSymlink: false
        )
        let fileLen = (try? fh.seekToEnd()) ?? 0
        return try? extractCentralEntry(central, from: fh, fileLength: fileLen, maxBytes: maxBytes)
    }

    /// Streams raw RFC-1951 DEFLATE bytes through Apple `compression_stream` (`COMPRESSION_ZLIB`),
    /// enforcing hard `maxBytes` and `out / in <= 100` (once `out > 4 MiB`) on every 16 KiB chunk.
    /// Zero-initializes `compression_stream` cleanly and only passes `COMPRESSION_STREAM_FINALIZE`
    /// once all compressed input has been consumed.
    private static func inflateDeflateStreamingSafeThrowing(_ compressed: Data, maxBytes: Int) throws -> Data {
        let stream = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        defer { stream.deallocate() }
        memset(stream, 0, MemoryLayout<compression_stream>.size)

        guard compression_stream_init(stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
            throw ZipDecoderError.corruptData
        }
        defer { compression_stream_destroy(stream) }

        let chunkSize = 16_384
        var outChunk = [UInt8](repeating: 0, count: chunkSize)
        var result = Data()
        result.reserveCapacity(min(maxBytes, max(4096, compressed.count * 2)))

        var failure: ZipDecoderError? = nil
        var finished = false
        let totalIn = compressed.count

        compressed.withUnsafeBytes { rawSrc in
            guard let srcBase = rawSrc.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                failure = .corruptData
                return
            }
            stream.pointee.src_ptr = srcBase
            stream.pointee.src_size = totalIn

            while !finished && failure == nil {
                let prevSrcRemaining = stream.pointee.src_size
                let produced: Int = outChunk.withUnsafeMutableBufferPointer { dstBuf -> Int in
                    guard let dstBase = dstBuf.baseAddress else { return -1 }
                    stream.pointee.dst_ptr = dstBase
                    stream.pointee.dst_size = chunkSize
                    // Only signal FINALIZE when all input has been fed or on final flush
                    let flags: Int32 = stream.pointee.src_size == 0
                        ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue)
                        : 0
                    let status = compression_stream_process(stream, flags)
                    let wrote = chunkSize - stream.pointee.dst_size
                    if status == COMPRESSION_STATUS_END {
                        finished = true
                    } else if status != COMPRESSION_STATUS_OK {
                        failure = .corruptData
                        return -1
                    }
                    return wrote
                }
                if produced < 0 {
                    if failure == nil { failure = .corruptData }
                    break
                }
                if produced > 0 {
                    if result.count + produced > maxBytes {
                        failure = .entryTooLarge(actual: UInt64(result.count + produced), limit: maxBytes)
                        break
                    }
                    result.append(contentsOf: outChunk.prefix(produced))

                    // Real-time Tier 4 ratio bomb check once output exceeds 4 MiB
                    let outCount = UInt64(result.count)
                    let consumedIn = UInt64(max(1, totalIn - stream.pointee.src_size))
                    if outCount > ratioCheckMinBytes && (outCount / consumedIn) > maxDecompressionRatio {
                        failure = .decompressionBomb
                        break
                    }
                } else if !finished {
                    // If no input was consumed and no output was produced, only allow one final flush step
                    if prevSrcRemaining == 0 {
                        failure = .corruptData
                        break
                    }
                    if stream.pointee.src_size == prevSrcRemaining {
                        failure = .corruptData
                        break
                    }
                }
            }
        }

        if let failure { throw failure }
        guard finished else { throw ZipDecoderError.corruptData }
        return result
    }

    private static func readLE16(_ data: Data, at offset: Int) -> UInt16 {
        let i = data.startIndex + offset
        return UInt16(data[i]) | (UInt16(data[i + 1]) << 8)
    }

    private static func readLE32(_ data: Data, at offset: Int) -> UInt32 {
        let i = data.startIndex + offset
        return UInt32(data[i])
            | (UInt32(data[i + 1]) << 8)
            | (UInt32(data[i + 2]) << 16)
            | (UInt32(data[i + 3]) << 24)
    }

    private static func readLE64(_ data: Data, at offset: Int) -> UInt64 {
        let lo = UInt64(readLE32(data, at: offset))
        let hi = UInt64(readLE32(data, at: offset + 4))
        return lo | (hi << 32)
    }
}
