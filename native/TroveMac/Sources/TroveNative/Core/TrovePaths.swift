import Darwin
import Foundation

/// Single source of truth for all out-of-library derived state directories.
/// Honors `TROVE_STATE_DIR` when set and non-empty — unless it resolves to a network volume
/// (SMB/NFS/WebDAV/AFP) or cloud-synced directory, in which case Trove refuses and falls back
/// to local high-speed `~/Library/Application Support/Trove` to prevent SQLite lock corruption.
enum TrovePaths {
    private static let networkFsTypes: Set<String> = [
        "smbfs", "nfs", "afpfs", "webdav", "cifs", "ftp", "sshfs", "acfs",
    ]
    private static let stateGuardLock = NSLock()
    private static var loggedRejectedStateDirs: Set<String> = []
    private(set) static var lastRejectedStateDirReason: String? = nil

    static func defaultLocalStateRoot() -> URL {
        let appSup = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
                .appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSup.appendingPathComponent("Trove", isDirectory: true)
    }

    /// Detects whether `url` resides on a remote network mount (SMB/NFS/WebDAV/etc.) or a
    /// cloud-synced directory that is unsafe for SQLite WAL catalogs, mmap vector indexes,
    /// and thumbnail caches.
    static func unsafeStateDirReason(for url: URL) -> String? {
        let standardized = url.standardizedFileURL
        let lowerPath = standardized.path.lowercased()
        if lowerPath.contains("/library/mobile documents/")
            || lowerPath.contains("/library/cloudstorage/")
            || lowerPath.contains("/dropbox/")
            || lowerPath.contains("/onedrive/")
            || lowerPath.contains("/google drive/")
        {
            return "cloud-synced directory"
        }

        // Walk up to the nearest existing ancestor so non-existent leaf paths under `/Volumes/NAS/...`
        // are still caught via `statfs`.
        var probe = standardized
        let fm = FileManager.default
        while !fm.fileExists(atPath: probe.path) {
            let parent = probe.deletingLastPathComponent()
            if parent.path == probe.path { break }
            probe = parent
        }
        var st = statfs()
        if statfs(probe.path, &st) == 0 {
            let fsType: String = withUnsafePointer(to: &st.f_fstypename) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(MFSTYPENAMELEN)) { cstr in
                    String(cString: cstr).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                }
            }
            if networkFsTypes.contains(fsType) {
                return "network volume (\(fsType))"
            }
            if (st.f_flags & UInt32(MNT_LOCAL)) == 0 {
                return "non-local volume (\(fsType.isEmpty ? "remote" : fsType))"
            }
        }
        return nil
    }

    static func stateRoot() -> URL {
        if let raw = ProcessInfo.processInfo.environment["TROVE_STATE_DIR"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty
        {
            let expanded = (raw as NSString).expandingTildeInPath
            let candidate = URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL
            if let reason = unsafeStateDirReason(for: candidate) {
                let shouldLog: Bool = stateGuardLock.withLock {
                    lastRejectedStateDirReason = "\(reason): \(candidate.path)"
                    return loggedRejectedStateDirs.insert(candidate.path).inserted
                }
                if shouldLog {
                    fputs("[TrovePaths] Refusing unsafe TROVE_STATE_DIR on \(reason) (\(candidate.path)); falling back to local Application Support.\n", stderr)
                }
                return defaultLocalStateRoot()
            }
            return candidate
        }
        return defaultLocalStateRoot()
    }

    static func appSupportDir() -> URL {
        ensureDirectory(stateRoot())
    }

    static func nativeThumbCacheDir() -> URL {
        ensureDirectory(stateRoot().appendingPathComponent("thumbcache/native", isDirectory: true))
    }

    static func modelsDir() -> URL {
        ensureDirectory(stateRoot().appendingPathComponent("models", isDirectory: true))
    }

    static func v7MetaDir() -> URL {
        ensureDirectory(stateRoot().appendingPathComponent("v7_meta", isDirectory: true))
    }

    static func ocrDir() -> URL {
        ensureDirectory(stateRoot().appendingPathComponent("ocr", isDirectory: true))
    }

    static func visionDir() -> URL {
        ensureDirectory(stateRoot().appendingPathComponent("vision", isDirectory: true))
    }

    static func indexCacheDir() -> URL {
        ensureDirectory(stateRoot().appendingPathComponent("libindex", isDirectory: true))
    }

    static func journalDir() -> URL {
        ensureDirectory(stateRoot().appendingPathComponent("m2-journal", isDirectory: true))
    }

    static func semanticDir() -> URL {
        ensureDirectory(stateRoot().appendingPathComponent("semantic", isDirectory: true))
    }

    static func faceCacheDir() -> URL {
        ensureDirectory(stateRoot().appendingPathComponent("facecache", isDirectory: true))
    }

    static func clipboardStagingDir() -> URL {
        ensureDirectory(stateRoot().appendingPathComponent("tmp/clipboard", isDirectory: true))
    }

    static func watchStateDir() -> URL {
        ensureDirectory(stateRoot().appendingPathComponent("watch-state", isDirectory: true))
    }

    static func watchRulesFile() -> URL {
        appSupportDir().appendingPathComponent("watch-rules.json")
    }

    static func ingestTokenFile() -> URL {
        appSupportDir().appendingPathComponent("ingest-token.txt")
    }

    static func ingestConfigFile() -> URL {
        appSupportDir().appendingPathComponent("ingest-config.json")
    }

    static func collectRulesFile() -> URL {
        appSupportDir().appendingPathComponent("collect-rules.json")
    }

    static func inPlaceRegistryFile() -> URL {
        stateRoot().appendingPathComponent("inplace_registry.json")
    }

    /// Out-of-library empty sentinel anchor directory for the zero-copy Apple Photos virtual mount.
    /// Contains zero media files; all catalog metadata lives in `STATE_DIR/inplace/<library_id>/`.
    static func applePhotosMountRoot() -> URL {
        ensureDirectory(stateRoot().appendingPathComponent("apple-photos/system-photos-library", isDirectory: true))
    }

    static func applePhotosStagingDir() -> URL {
        ensureDirectory(stateRoot().appendingPathComponent("tmp/apple-photos-stage", isDirectory: true))
    }

    static func inPlaceIngestDestinationsFile() -> URL {
        appSupportDir().appendingPathComponent("inplace-ingest-destinations.json")
    }

    static func logsDir() -> URL {
        ensureDirectory(stateRoot().appendingPathComponent("logs", isDirectory: true))
    }

    static func conflictStageDir() -> URL {
        ensureDirectory(stateRoot().appendingPathComponent("tmp/conflict-stage", isDirectory: true))
    }

    /// Regenerable derived cache subdirectories under `STATE_DIR` that must be excluded
    /// from Time Machine / macOS backups (`NSURLIsExcludedFromBackupKey`).
    /// User-precious state (`inplace/`, `v7_meta/`, `backups/`, `shelf-state/`, `sidebar-state/`,
    /// `video-bookmarks/`, and JSON configs) deliberately remains eligible for backup.
    static let backupExcludedSubdirectoryNames: [String] = [
        "thumbcache",
        "models",
        "libindex",
        "semantic",
        "facecache",
        "vision",
        "tmp",
        "logs",
    ]

    private static let backupExclusionLock = NSLock()
    private static var appliedBackupExclusionRoots: Set<String> = []

    /// Marks regenerable cache subdirectories under `STATE_DIR` with `isExcludedFromBackup = true`.
    /// Idempotent and safe to call on startup or after `TROVE_STATE_DIR` changes.
    static func applyBackupExclusionsIfNeeded(force: Bool = false) {
        let root = stateRoot().standardizedFileURL
        let shouldRun: Bool = backupExclusionLock.withLock {
            if !force && appliedBackupExclusionRoots.contains(root.path) {
                return false
            }
            appliedBackupExclusionRoots.insert(root.path)
            return true
        }
        guard shouldRun else { return }

        let fm = FileManager.default
        for name in backupExcludedSubdirectoryNames {
            let subURL = root.appendingPathComponent(name, isDirectory: true)
            if fm.fileExists(atPath: subURL.path) {
                markExcludedFromBackup(subURL)
            }
        }
    }

    @discardableResult
    static func markExcludedFromBackup(_ url: URL) -> Bool {
        var mutableURL = url.standardizedFileURL
        var vals = URLResourceValues()
        vals.isExcludedFromBackup = true
        do {
            try mutableURL.setResourceValues(vals)
            return true
        } catch {
            return false
        }
    }

    private static func shouldExcludeDirectoryFromBackup(_ url: URL) -> Bool {
        let rootPath = stateRoot().standardizedFileURL.path
        let stdPath = url.standardizedFileURL.path
        guard stdPath.hasPrefix(rootPath + "/") else { return false }
        let rel = String(stdPath.dropFirst(rootPath.count + 1))
        guard let firstComponent = rel.split(separator: "/").first else { return false }
        return backupExcludedSubdirectoryNames.contains(String(firstComponent))
    }

    static func shelfStateDir() -> URL {
        ensureDirectory(stateRoot().appendingPathComponent("shelf-state", isDirectory: true))
    }

    static func loadShelfItemIds(forLibraryKey key: String) -> [String] {
        let clean = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return [] }
        let file = shelfStateDir().appendingPathComponent("\(clean).json")
        guard let data = try? Data(contentsOf: file),
              let ids = try? JSONDecoder().decode([String].self, from: data)
        else { return [] }
        return ids
    }

    static func saveShelfItemIds(_ ids: [String], forLibraryKey key: String) {
        let clean = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        let file = shelfStateDir().appendingPathComponent("\(clean).json")
        if ids.isEmpty {
            try? FileManager.default.removeItem(at: file)
            return
        }
        if let data = try? JSONEncoder().encode(ids) {
            try? data.write(to: file, options: .atomic)
        }
    }

    static func sidebarStateDir() -> URL {
        ensureDirectory(stateRoot().appendingPathComponent("sidebar-state", isDirectory: true))
    }

    static func folderColorsFile(forLibraryKey key: String) -> URL {
        sidebarStateDir().appendingPathComponent("\(key).folder-colors.json")
    }

    static func loadFolderColors(forLibraryKey key: String) -> [String: String] {
        let clean = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return [:] }
        let file = folderColorsFile(forLibraryKey: clean)
        guard let data = try? Data(contentsOf: file),
              let map = try? JSONDecoder().decode([String: String].self, from: data)
        else { return [:] }
        return map
    }

    static func saveFolderColors(_ colors: [String: String], forLibraryKey key: String) {
        let clean = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        let file = folderColorsFile(forLibraryKey: clean)
        if let data = try? JSONEncoder().encode(colors) {
            try? data.write(to: file, options: .atomic)
        }
    }

    static func lightboxRotationsFile(forLibraryKey key: String) -> URL {
        sidebarStateDir().appendingPathComponent("\(key).rotations.json")
    }

    static func loadLightboxRotations(forLibraryKey key: String) -> [String: Int] {
        let clean = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return [:] }
        let file = lightboxRotationsFile(forLibraryKey: clean)
        guard let data = try? Data(contentsOf: file),
              let map = try? JSONDecoder().decode([String: Int].self, from: data)
        else { return [:] }
        return map
    }

    static func saveLightboxRotations(_ map: [String: Int], forLibraryKey key: String) {
        let clean = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        let file = lightboxRotationsFile(forLibraryKey: clean)
        if let data = try? JSONEncoder().encode(map) {
            try? data.write(to: file, options: .atomic)
        }
    }

    static func loadInPlaceIngestDestination(forLibraryKey libraryKey: String) -> String? {
        let key = libraryKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return nil }
        let file = inPlaceIngestDestinationsFile()
        guard let data = try? Data(contentsOf: file),
              let map = try? JSONDecoder().decode([String: String].self, from: data),
              let path = map[key],
              !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        return path
    }

    static func saveInPlaceIngestDestination(_ dirPath: String?, forLibraryKey libraryKey: String) {
        let key = libraryKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
        let file = inPlaceIngestDestinationsFile()
        var map: [String: String] = {
            if let data = try? Data(contentsOf: file),
               let decoded = try? JSONDecoder().decode([String: String].self, from: data)
            {
                return decoded
            }
            return [:]
        }()
        if let dirPath, !dirPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            map[key] = URL(fileURLWithPath: dirPath).standardizedFileURL.path
        } else {
            map.removeValue(forKey: key)
        }
        if let data = try? JSONEncoder().encode(map) {
            try? data.write(to: file, options: .atomic)
        }
    }

    static func cleanupStaleClipboardStaging(olderThanSeconds: TimeInterval = 3600) {
        let dir = clipboardStagingDir()
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        let cutoff = Date().addingTimeInterval(-max(60, olderThanSeconds))
        for url in entries {
            let mdate = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if let mdate, mdate < cutoff {
                try? fm.removeItem(at: url)
            }
        }
    }

    @discardableResult
    static func ensureDirectory(_ url: URL) -> URL {
        let fm = FileManager.default
        let existed = fm.fileExists(atPath: url.path)
        if !existed {
            do {
                try fm.createDirectory(at: url, withIntermediateDirectories: true)
            } catch {
                fputs("[TrovePaths] createDirectory failed for \(url.path): \(error.localizedDescription)\n", stderr)
            }
        }
        if !existed && shouldExcludeDirectoryFromBackup(url) {
            markExcludedFromBackup(url)
        }
        return url
    }

    private static let keyLock = NSLock()
    private static var registeredKeys: [String: String] = [:]

    private static func normalizedPathVariants(for libraryURL: URL) -> [String] {
        let std = libraryURL.standardizedFileURL.path
        let resolved = libraryURL.standardizedFileURL.resolvingSymlinksInPath().path
        if resolved != std && !resolved.isEmpty {
            return [std, resolved]
        }
        return [std]
    }

    private static func sanitizeLibraryKey(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.count <= 128,
              !trimmed.contains("/"),
              !trimmed.contains("\\"),
              !trimmed.contains(".."),
              !trimmed.contains("\0")
        else { return nil }
        return trimmed
    }

    /// Registers Rust's stable cross-rename/relocation `library_key` for `libraryURL`.
    static func registerStableLibraryKey(_ stableKey: String, for libraryURL: URL) {
        guard let clean = sanitizeLibraryKey(stableKey) else { return }
        let variants = normalizedPathVariants(for: libraryURL)
        keyLock.withLock {
            for p in variants {
                registeredKeys[p] = clean
            }
        }
    }

    /// Registers `summary["library_key"]` and losslessly migrates existing derived caches
    /// from legacy FNV64 / SHA-1 path keys when the new stable key path does not yet exist.
    static func registerAndMigrateLibraryKey(fromSummary summary: [String: Any], for libraryURL: URL) {
        guard let rawStable = summary["library_key"] as? String,
              let stableKey = sanitizeLibraryKey(rawStable)
        else { return }

        registerStableLibraryKey(stableKey, for: libraryURL)

        var legacyKeys: [String] = []
        var seen: Set<String> = [stableKey]
        func appendLegacy(_ candidate: String?) {
            guard let raw = candidate, let clean = sanitizeLibraryKey(raw), seen.insert(clean).inserted else { return }
            legacyKeys.append(clean)
        }

        appendLegacy(legacyFNV64LibraryKey(for: libraryURL))
        let resolvedURL = libraryURL.standardizedFileURL.resolvingSymlinksInPath()
        if resolvedURL.path != libraryURL.standardizedFileURL.path {
            appendLegacy(legacyFNV64LibraryKey(for: resolvedURL))
        }
        appendLegacy(summary["legacy_sha1_key"] as? String)
        appendLegacy(summary["legacy_library_key"] as? String)

        guard !legacyKeys.isEmpty else { return }

        migrateFileIfNeeded(
            in: v7MetaDir(),
            targetName: "\(stableKey).json",
            legacyNames: legacyKeys.map { "\($0).json" }
        )
        migrateFileIfNeeded(
            in: ocrDir(),
            targetName: "\(stableKey).json",
            legacyNames: legacyKeys.map { "\($0).json" }
        )
        migrateFileIfNeeded(
            in: ocrDir(),
            targetName: "\(stableKey).empty.json",
            legacyNames: legacyKeys.map { "\($0).empty.json" }
        )
        migrateDirectoryIfNeeded(in: visionDir(), targetName: stableKey, legacyNames: legacyKeys)
        migrateDirectoryIfNeeded(in: semanticDir(), targetName: stableKey, legacyNames: legacyKeys)
        migrateDirectoryIfNeeded(in: faceCacheDir(), targetName: stableKey, legacyNames: legacyKeys)
    }

    private static func migrateFileIfNeeded(in dir: URL, targetName: String, legacyNames: [String]) {
        let fm = FileManager.default
        let target = dir.appendingPathComponent(targetName)
        if fm.fileExists(atPath: target.path) { return }
        for legacyName in legacyNames {
            let src = dir.appendingPathComponent(legacyName)
            guard fm.fileExists(atPath: src.path) else { continue }
            do {
                try fm.moveItem(at: src, to: target)
                return
            } catch {
                fputs("[TrovePaths] migrate file \(src.lastPathComponent) -> \(targetName) failed: \(error.localizedDescription)\n", stderr)
            }
        }
    }

    private static func migrateDirectoryIfNeeded(in dir: URL, targetName: String, legacyNames: [String]) {
        let fm = FileManager.default
        let target = dir.appendingPathComponent(targetName, isDirectory: true)
        if fm.fileExists(atPath: target.path) {
            let existing = (try? fm.contentsOfDirectory(atPath: target.path)) ?? []
            if !existing.isEmpty { return }
        }
        for legacyName in legacyNames {
            let src = dir.appendingPathComponent(legacyName, isDirectory: true)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: src.path, isDirectory: &isDir), isDir.boolValue else { continue }
            let srcItems = (try? fm.contentsOfDirectory(atPath: src.path)) ?? []
            guard !srcItems.isEmpty else { continue }
            if fm.fileExists(atPath: target.path) {
                try? fm.removeItem(at: target)
            }
            do {
                try fm.moveItem(at: src, to: target)
                return
            } catch {
                fputs("[TrovePaths] migrate dir \(src.lastPathComponent) -> \(targetName) failed: \(error.localizedDescription)\n", stderr)
            }
        }
    }

    /// Legacy path-derived key (stem + 64-bit FNV hash), kept for backward-compatible cache migration
    /// and fallback when a library has not yet registered a Rust stable `library_key`.
    static func legacyFNV64LibraryKey(for libraryURL: URL) -> String {
        let std = libraryURL.standardizedFileURL.path
        var h1: UInt64 = 0xcbf29ce484222325
        var h2: UInt64 = 0x84222325cbf29ce4
        for byte in std.utf8 {
            h1 ^= UInt64(byte)
            h1 &*= 0x100000001b3
            h2 &*= 0x100000001b3
            h2 ^= UInt64(byte) &+ 0x9e3779b9
        }
        let stem = libraryURL.deletingPathExtension().lastPathComponent
            .replacingOccurrences(of: "/", with: "_")
            .prefix(24)
        return "\(stem)_\(String(format: "%08llx%08llx", h1 & 0xffffffff, h2 & 0xffffffff))"
    }

    /// Unified per-library directory key: prefers Rust's registered stable `library_key`
    /// and falls back to the deterministic legacy FNV64 path key.
    static func libraryKey(for libraryURL: URL) -> String {
        let variants = normalizedPathVariants(for: libraryURL)
        if let registered = keyLock.withLock({ () -> String? in
            for p in variants {
                if let hit = registeredKeys[p] { return hit }
            }
            return nil
        }) {
            return registered
        }
        return legacyFNV64LibraryKey(for: libraryURL)
    }

    struct DerivedCacheAvailability: Equatable, Sendable {
        let hasV7Meta: Bool
        let hasOCR: Bool
        let hasSemantic: Bool
        let hasFaceCache: Bool
        let hasVision: Bool

        var hasAny: Bool {
            hasV7Meta || hasOCR || hasSemantic || hasFaceCache || hasVision
        }
    }

    /// Read-only inspection of derived caches (`v7_meta`, `ocr`, `semantic`, `facecache`, `vision`)
    /// under `STATE_DIR` across all historical keys for a library (does not create directories).
    static func detectDerivedCaches(
        for libraryURL: URL,
        extraCandidateKeys: [String] = []
    ) -> DerivedCacheAvailability {
        let root = stateRoot()
        let fm = FileManager.default

        var candidateKeys: [String] = []
        var seen = Set<String>()
        func appendKey(_ raw: String?) {
            guard let raw, let clean = sanitizeLibraryKey(raw), seen.insert(clean).inserted else { return }
            candidateKeys.append(clean)
        }

        for extra in extraCandidateKeys {
            appendKey(extra)
        }
        appendKey(libraryKey(for: libraryURL))
        appendKey(legacyFNV64LibraryKey(for: libraryURL))
        let resolvedURL = libraryURL.standardizedFileURL.resolvingSymlinksInPath()
        if resolvedURL.path != libraryURL.standardizedFileURL.path {
            appendKey(legacyFNV64LibraryKey(for: resolvedURL))
        }

        // Also inspect STATE_DIR/library_registry.json for stable_library_key / legacy_library_key.
        let regFile = root.appendingPathComponent("library_registry.json")
        if let data = try? Data(contentsOf: regFile),
           let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           let libs = obj["libraries"] as? [[String: Any]]
        {
            let targetVariants = Set(normalizedPathVariants(for: libraryURL).map {
                $0.hasSuffix("/") && $0.count > 1 ? String($0.dropLast()) : $0
            })
            for entry in libs {
                let rawP = (entry["path"] as? String) ?? ""
                let normP = (entry["norm_path"] as? String) ?? ""
                let cleanRaw = rawP.hasSuffix("/") && rawP.count > 1 ? String(rawP.dropLast()) : rawP
                let cleanNorm = normP.hasSuffix("/") && normP.count > 1 ? String(normP.dropLast()) : normP
                if targetVariants.contains(cleanRaw) || targetVariants.contains(cleanNorm) {
                    appendKey(entry["library_key"] as? String)
                    appendKey(entry["legacy_library_key"] as? String)
                }
            }
        }

        let v7Dir = root.appendingPathComponent("v7_meta", isDirectory: true)
        let ocrDirURL = root.appendingPathComponent("ocr", isDirectory: true)
        let semanticDirURL = root.appendingPathComponent("semantic", isDirectory: true)
        let faceDirURL = root.appendingPathComponent("facecache", isDirectory: true)
        let visionDirURL = root.appendingPathComponent("vision", isDirectory: true)

        func hasNonEmptyDir(_ dir: URL) -> Bool {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue else { return false }
            let items = (try? fm.contentsOfDirectory(atPath: dir.path)) ?? []
            return !items.isEmpty
        }

        var hasV7 = false
        var hasOCR = false
        var hasSemantic = false
        var hasFace = false
        var hasVision = false

        for key in candidateKeys {
            if !hasV7 && fm.fileExists(atPath: v7Dir.appendingPathComponent("\(key).json").path) {
                hasV7 = true
            }
            if !hasOCR && (
                fm.fileExists(atPath: ocrDirURL.appendingPathComponent("\(key).json").path)
                || fm.fileExists(atPath: ocrDirURL.appendingPathComponent("\(key).empty.json").path)
            ) {
                hasOCR = true
            }
            if !hasSemantic && hasNonEmptyDir(semanticDirURL.appendingPathComponent(key, isDirectory: true)) {
                hasSemantic = true
            }
            if !hasFace && hasNonEmptyDir(faceDirURL.appendingPathComponent(key, isDirectory: true)) {
                hasFace = true
            }
            if !hasVision && hasNonEmptyDir(visionDirURL.appendingPathComponent(key, isDirectory: true)) {
                hasVision = true
            }
        }

        return DerivedCacheAvailability(
            hasV7Meta: hasV7,
            hasOCR: hasOCR,
            hasSemantic: hasSemantic,
            hasFaceCache: hasFace,
            hasVision: hasVision
        )
    }

    // MARK: - Video Timecode Bookmarks Persistence (STATE_DIR/video-bookmarks/<library_key>.json)

    private static func videoBookmarksFile(forLibraryKey key: String) -> URL {
        let dir = ensureDirectory(stateRoot().appendingPathComponent("video-bookmarks", isDirectory: true))
        let safeKey = sanitizeLibraryKey(key) ?? "default"
        return dir.appendingPathComponent("\(safeKey).json")
    }

    static func loadVideoBookmarks(forLibraryKey key: String, itemId: String) -> [LightboxVideoBookmark] {
        guard !itemId.isEmpty else { return [] }
        let file = videoBookmarksFile(forLibraryKey: key)
        guard let data = try? Data(contentsOf: file),
              let map = try? JSONDecoder().decode([String: [LightboxVideoBookmark]].self, from: data)
        else { return [] }
        return map[itemId] ?? []
    }

    static func saveVideoBookmarks(_ bookmarks: [LightboxVideoBookmark], forLibraryKey key: String, itemId: String) {
        guard !itemId.isEmpty else { return }
        let file = videoBookmarksFile(forLibraryKey: key)
        var map: [String: [LightboxVideoBookmark]] = [:]
        if let data = try? Data(contentsOf: file),
           let existing = try? JSONDecoder().decode([String: [LightboxVideoBookmark]].self, from: data)
        {
            map = existing
        }
        if bookmarks.isEmpty {
            map.removeValue(forKey: itemId)
        } else {
            map[itemId] = bookmarks
        }
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        if let encoded = try? enc.encode(map) {
            try? encoded.write(to: file, options: .atomic)
        }
    }
}
