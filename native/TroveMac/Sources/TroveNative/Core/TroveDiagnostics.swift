import AppKit
import Darwin
import Foundation
import Metal
import OSLog
import SQLite3
import UniformTypeIdentifiers

/// Unified OSLog + rotating out-of-library file logger, Safe Mode detector,
/// and privacy-redacted `.zip` diagnostic bundle exporter (`STATE_DIR/logs/`).
final class TroveDiagnostics: @unchecked Sendable {
    static let shared = TroveDiagnostics()

    enum Category: String {
        case app = "app"
        case library = "library"
        case ingest = "ingest"
        case ui = "ui"
        case export = "export"
        case security = "security"
    }

    enum Level: String {
        case debug = "DEBUG"
        case info = "INFO"
        case warning = "WARN"
        case error = "ERROR"
    }

    struct SQLiteHealthSnapshot: Codable, Equatable, Sendable {
        let applicable: Bool
        let engine: String
        let dbExists: Bool
        let dbSizeBytes: Int64
        let walSizeBytes: Int64
        let shmSizeBytes: Int64
        let walLargeWarning: Bool
        let quickCheckOK: Bool
        let quickCheckMessages: [String]
        let journalMode: String?
        let userVersion: Int?
        let pageSize: Int?
        let pageCount: Int?
        let freelistCount: Int?
        let walAutoCheckpoint: Int?
        let errorMessage: String?
    }

    struct RedactedDiagnosticsBundleSummary: Equatable, Sendable {
        let zipURL: URL
        let zipBytes: Int64
        let includedCrashReportCount: Int
        let sqliteQuickCheckOK: Bool?
    }

    /// True if launched while holding Option (`⌥`), or passed `--safe-mode` / `TROVE_SAFE_MODE=1`.
    static let launchedInSafeMode: Bool = {
        let args = CommandLine.arguments
        if args.contains("--safe-mode") { return true }
        if ProcessInfo.processInfo.environment["TROVE_SAFE_MODE"] == "1" { return true }
        #if TROVE_VERIFY
        // Ignore verify harnesses unless Safe Mode was explicitly requested
        if args.contains("--live-ui-test") || args.contains("--e2e-suite") || args.contains("--scale-500k-stress") {
            return false
        }
        #endif
        return NSEvent.modifierFlags.contains(.option)
    }()

    private let subsystem = "com.trove.native"
    private let ioQueue = DispatchQueue(label: "com.trove.diagnostics.log", qos: .utility)
    private let maxFileBytes: UInt64 = 2 * 1024 * 1024
    private let maxRotations = 3
    private let dateFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private var loggers: [Category: Logger] = [:]
    private let loggerLock = NSLock()

    private init() {}

    static func logsDir() -> URL {
        TrovePaths.ensureDirectory(TrovePaths.stateRoot().appendingPathComponent("logs", isDirectory: true))
    }

    static func primaryLogURL() -> URL {
        logsDir().appendingPathComponent("trove.log")
    }

    private func osLogger(for category: Category) -> Logger {
        loggerLock.withLock {
            if let existing = loggers[category] { return existing }
            let created = Logger(subsystem: subsystem, category: category.rawValue)
            loggers[category] = created
            return created
        }
    }

    func log(
        _ message: String,
        level: Level = .info,
        category: Category = .app
    ) {
        let logger = osLogger(for: category)
        switch level {
        case .debug:
            logger.debug("\(message, privacy: .public)")
        case .info:
            logger.info("\(message, privacy: .public)")
        case .warning:
            logger.warning("\(message, privacy: .public)")
        case .error:
            logger.error("\(message, privacy: .public)")
        }

        let stamp = dateFormatter.string(from: Date())
        let line = "[\(stamp)] [\(level.rawValue)] [\(category.rawValue)] \(message)\n"
        ioQueue.async { [weak self] in
            self?.appendRotatingLine(line)
        }
    }

    private func appendRotatingLine(_ line: String) {
        let url = Self.primaryLogURL()
        let fm = FileManager.default
        rotateIfNeeded(at: url, fm: fm)
        guard let data = line.data(using: .utf8) else { return }
        if !fm.fileExists(atPath: url.path) {
            fm.createFile(atPath: url.path, contents: data)
            return
        }
        do {
            let fh = try FileHandle(forWritingTo: url)
            defer { try? fh.close() }
            try fh.seekToEnd()
            try fh.write(contentsOf: data)
        } catch {
            // Best-effort diagnostics logging must never throw or disturb UX.
        }
    }

    private func rotateIfNeeded(at url: URL, fm: FileManager) {
        guard let attrs = try? fm.attributesOfItem(atPath: url.path),
              let sz = attrs[.size] as? NSNumber,
              sz.uint64Value >= maxFileBytes
        else { return }
        let dir = url.deletingLastPathComponent()
        for idx in stride(from: maxRotations, through: 1, by: -1) {
            let src = idx == 1 ? url : dir.appendingPathComponent("trove.\(idx - 1).log")
            let dst = dir.appendingPathComponent("trove.\(idx).log")
            if fm.fileExists(atPath: dst.path) {
                try? fm.removeItem(at: dst)
            }
            if fm.fileExists(atPath: src.path) {
                try? fm.moveItem(at: src, to: dst)
            }
        }
    }

    // MARK: - Strict Privacy Redaction

    /// Privacy-safe redaction: scrubs home username, library root path, extra absolute paths
    /// (recent libraries, watch folders, MCP allow-roots), private folder names, and auth tokens.
    static func redact(
        _ input: String,
        libraryPath: String? = nil,
        privateFolderNames: [String] = [],
        extraRedactedPaths: [String] = []
    ) -> String {
        var out = input
        if let lp = libraryPath, !lp.isEmpty {
            out = out.replacingOccurrences(of: lp, with: "<LIBRARY_ROOT>")
            if let encodedLP = lp.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed), encodedLP != lp {
                out = out.replacingOccurrences(of: encodedLP, with: "<LIBRARY_ROOT>")
            }
        }

        // Scrub extra absolute paths longest-first so nested prefixes don't leave partial leaks.
        let sortedExtras = extraRedactedPaths
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { $0.count >= 4 }
            .sorted { $0.count > $1.count }
        for path in sortedExtras {
            out = out.replacingOccurrences(of: path, with: "<REDACTED_PATH>")
            if let encoded = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed), encoded != path {
                out = out.replacingOccurrences(of: encoded, with: "<REDACTED_PATH>")
            }
        }

        let home = NSHomeDirectory()
        if !home.isEmpty {
            out = out.replacingOccurrences(of: home, with: "~")
            if let encodedHome = home.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed), encodedHome != home {
                out = out.replacingOccurrences(of: encodedHome, with: "~")
            }
        }

        let user = NSUserName()
        if !user.isEmpty && user.count >= 2 {
            out = out.replacingOccurrences(of: "/Users/\(user)", with: "/Users/<USER>")
            out = out.replacingOccurrences(of: "Users/\(user)", with: "Users/<USER>")
        }

        let sortedPrivateNames = privateFolderNames
            .filter { $0.count >= 2 }
            .sorted { $0.count > $1.count }
        for name in sortedPrivateNames {
            out = out.replacingOccurrences(of: name, with: "<PRIVATE_FOLDER>")
        }

        // Scrub X-Trove-Token, Bearer, and key=value token strings.
        if let regex = Self.tokenRedactionRegex {
            let range = NSRange(out.startIndex..<out.endIndex, in: out)
            out = regex.stringByReplacingMatches(in: out, options: [], range: range, withTemplate: "$1=<REDACTED>")
        }
        if let bearerRegex = Self.bearerRedactionRegex {
            let range = NSRange(out.startIndex..<out.endIndex, in: out)
            out = bearerRegex.stringByReplacingMatches(in: out, options: [], range: range, withTemplate: "Bearer <REDACTED>")
        }
        return out
    }

    private static let tokenRedactionRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: "(x-trove-token|review-token|token|secret|authorization|api[_-]?key)[=:\\s\"']+[A-Za-z0-9_\\-\\.]{10,}",
        options: [.caseInsensitive]
    )

    private static let bearerRedactionRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: "Bearer\\s+[A-Za-z0-9_\\-\\.]{10,}",
        options: [.caseInsensitive]
    )

    private static func currentMemoryFootprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr: kern_return_t = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
            }
        }
        if kr == KERN_SUCCESS {
            return Double(info.phys_footprint) / (1024.0 * 1024.0)
        }
        return 0
    }

    // MARK: - Read-Only SQLite `quick_check` & WAL Health Inspection

    /// Inspects `catalog.sqlite` in strictly read-only mode (`SQLITE_OPEN_READONLY`, zero writes).
    static func inspectSQLiteHealth(
        libraryPath: String,
        libraryKind: LibraryKind,
        libraryKey: String?
    ) -> SQLiteHealthSnapshot {
        guard !libraryPath.isEmpty else {
            return SQLiteHealthSnapshot(
                applicable: false,
                engine: "none",
                dbExists: false,
                dbSizeBytes: 0,
                walSizeBytes: 0,
                shmSizeBytes: 0,
                walLargeWarning: false,
                quickCheckOK: true,
                quickCheckMessages: [],
                journalMode: nil,
                userVersion: nil,
                pageSize: nil,
                pageCount: nil,
                freelistCount: nil,
                walAutoCheckpoint: nil,
                errorMessage: nil
            )
        }

        if libraryKind == .eagleLegacy {
            return SQLiteHealthSnapshot(
                applicable: false,
                engine: "eagle_legacy",
                dbExists: false,
                dbSizeBytes: 0,
                walSizeBytes: 0,
                shmSizeBytes: 0,
                walLargeWarning: false,
                quickCheckOK: true,
                quickCheckMessages: [],
                journalMode: nil,
                userVersion: nil,
                pageSize: nil,
                pageCount: nil,
                freelistCount: nil,
                walAutoCheckpoint: nil,
                errorMessage: nil
            )
        }

        let catalogURL: URL? = resolveCatalogSQLiteURL(
            libraryPath: libraryPath,
            libraryKind: libraryKind,
            libraryKey: libraryKey
        )
        let fm = FileManager.default
        guard let dbURL = catalogURL, fm.fileExists(atPath: dbURL.path) else {
            return SQLiteHealthSnapshot(
                applicable: true,
                engine: libraryKind.rawValue,
                dbExists: false,
                dbSizeBytes: 0,
                walSizeBytes: 0,
                shmSizeBytes: 0,
                walLargeWarning: false,
                quickCheckOK: false,
                quickCheckMessages: [],
                journalMode: nil,
                userVersion: nil,
                pageSize: nil,
                pageCount: nil,
                freelistCount: nil,
                walAutoCheckpoint: nil,
                errorMessage: "catalog.sqlite not found"
            )
        }

        func fileSize(_ path: String) -> Int64 {
            ((try? fm.attributesOfItem(atPath: path))?[.size] as? NSNumber)?.int64Value ?? 0
        }

        let dbBytes = fileSize(dbURL.path)
        let walBytes = fileSize(dbURL.path + "-wal")
        let shmBytes = fileSize(dbURL.path + "-shm")
        let walLarge = walBytes > 64 * 1024 * 1024

        var db: OpaquePointer?
        let rc = sqlite3_open_v2(dbURL.path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil)
        guard rc == SQLITE_OK, let handle = db else {
            let errText = db.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "sqlite3_open_v2 failed (\(rc))"
            if let db { sqlite3_close(db) }
            return SQLiteHealthSnapshot(
                applicable: true,
                engine: libraryKind.rawValue,
                dbExists: true,
                dbSizeBytes: dbBytes,
                walSizeBytes: walBytes,
                shmSizeBytes: shmBytes,
                walLargeWarning: walLarge,
                quickCheckOK: false,
                quickCheckMessages: [],
                journalMode: nil,
                userVersion: nil,
                pageSize: nil,
                pageCount: nil,
                freelistCount: nil,
                walAutoCheckpoint: nil,
                errorMessage: errText
            )
        }
        defer { sqlite3_close(handle) }

        sqlite3_busy_timeout(handle, 1500)

        func queryStrings(_ sql: String) -> [String] {
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
            defer { sqlite3_finalize(stmt) }
            var rows: [String] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let cstr = sqlite3_column_text(stmt, 0) {
                    rows.append(String(cString: cstr))
                }
            }
            return rows
        }

        func queryInt(_ sql: String) -> Int? {
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
            return Int(sqlite3_column_int64(stmt, 0))
        }

        let quickRows = queryStrings("PRAGMA quick_check(10);")
        let quickOK = !quickRows.isEmpty && quickRows.allSatisfy { $0.lowercased() == "ok" }
        let journalMode = queryStrings("PRAGMA journal_mode;").first
        let userVersion = queryInt("PRAGMA user_version;")
        let pageSize = queryInt("PRAGMA page_size;")
        let pageCount = queryInt("PRAGMA page_count;")
        let freelistCount = queryInt("PRAGMA freelist_count;")
        let walAutoCheckpoint = queryInt("PRAGMA wal_autocheckpoint;")

        return SQLiteHealthSnapshot(
            applicable: true,
            engine: libraryKind.rawValue,
            dbExists: true,
            dbSizeBytes: dbBytes,
            walSizeBytes: walBytes,
            shmSizeBytes: shmBytes,
            walLargeWarning: walLarge,
            quickCheckOK: quickOK,
            quickCheckMessages: quickRows,
            journalMode: journalMode,
            userVersion: userVersion,
            pageSize: pageSize,
            pageCount: pageCount,
            freelistCount: freelistCount,
            walAutoCheckpoint: walAutoCheckpoint,
            errorMessage: nil
        )
    }

    static func resolveCatalogSQLiteURL(
        libraryPath: String,
        libraryKind: LibraryKind,
        libraryKey: String?
    ) -> URL? {
        let fm = FileManager.default
        if libraryKind == .troveManaged {
            return URL(fileURLWithPath: libraryPath).appendingPathComponent("catalog.sqlite")
        }
        if libraryKind == .inPlaceFolder {
            let inplaceRoot = TrovePaths.stateRoot().appendingPathComponent("inplace", isDirectory: true)
            if let key = libraryKey, !key.isEmpty {
                let direct = inplaceRoot.appendingPathComponent(key, isDirectory: true).appendingPathComponent("catalog.sqlite")
                if fm.fileExists(atPath: direct.path) {
                    return direct
                }
            }
            let regFile = TrovePaths.inPlaceRegistryFile()
            if let data = try? Data(contentsOf: regFile),
               let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
               let roots = obj["roots"] as? [[String: Any]]
            {
                let targetCanon = ImportPipelineController.canonicalNormalizedPath(URL(fileURLWithPath: libraryPath))
                for entry in roots {
                    guard let libId = (entry["library_id"] as? String) ?? (entry["libraryId"] as? String),
                          !libId.isEmpty
                    else { continue }
                    let rawPath = (entry["abs_path"] as? String)
                        ?? (entry["absPath"] as? String)
                        ?? (entry["norm_path"] as? String)
                        ?? (entry["normPath"] as? String)
                        ?? ""
                    if !rawPath.isEmpty {
                        let candCanon = ImportPipelineController.canonicalNormalizedPath(URL(fileURLWithPath: rawPath))
                        if candCanon == targetCanon {
                            return inplaceRoot.appendingPathComponent(libId, isDirectory: true).appendingPathComponent("catalog.sqlite")
                        }
                    }
                }
            }
        }
        return nil
    }

    // MARK: - Recent `Trove*.ips` Crash Log Collection (Strictly Redacted)

    private static func collectRecentCrashReports(
        maxFiles: Int = 5,
        maxAgeDays: Double = 30.0,
        maxBytesPerFile: Int = 512 * 1024,
        libraryPath: String?,
        privateFolderNames: [String],
        extraRedactedPaths: [String]
    ) -> [(filename: String, redactedContent: String)] {
        let fm = FileManager.default
        let searchDirs: [URL] = [
            fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/DiagnosticReports", isDirectory: true),
            URL(fileURLWithPath: "/Library/Logs/DiagnosticReports", isDirectory: true),
        ]
        let cutoffDate = Date().addingTimeInterval(-maxAgeDays * 86_400)
        var candidates: [(url: URL, modDate: Date)] = []

        for dir in searchDirs {
            guard let files = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
                options: [.skipsHiddenFiles]
            ) else { continue }
            for file in files {
                let nameLower = file.lastPathComponent.lowercased()
                guard nameLower.hasPrefix("trove"),
                      (nameLower.hasSuffix(".ips") || nameLower.hasSuffix(".crash"))
                else { continue }
                let rv = try? file.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey])
                guard rv?.isRegularFile == true else { continue }
                let modDate = rv?.contentModificationDate ?? Date.distantPast
                if modDate >= cutoffDate {
                    candidates.append((file, modDate))
                }
            }
        }

        candidates.sort { $0.modDate > $1.modDate }
        var out: [(filename: String, redactedContent: String)] = []
        var usedNames = Set<String>()
        for entry in candidates.prefix(maxFiles) {
            guard let rawData = try? Data(contentsOf: entry.url), !rawData.isEmpty else { continue }
            let slice = rawData.count > maxBytesPerFile ? rawData.prefix(maxBytesPerFile) : rawData
            guard let rawText = String(data: slice, encoding: .utf8) ?? String(data: slice, encoding: .isoLatin1) else {
                continue
            }
            let redactedText = Self.redact(
                rawText,
                libraryPath: libraryPath,
                privateFolderNames: privateFolderNames,
                extraRedactedPaths: extraRedactedPaths
            )
            var safeName = Self.redact(
                entry.url.lastPathComponent,
                libraryPath: libraryPath,
                privateFolderNames: privateFolderNames,
                extraRedactedPaths: extraRedactedPaths
            )
            if usedNames.contains(safeName) {
                safeName = "\(usedNames.count)_\(safeName)"
            }
            usedNames.insert(safeName)
            out.append((safeName, redactedText))
        }
        return out
    }

    // MARK: - Redacted Text Report (Backwards-Compatible)

    @MainActor
    func buildRedactedReport(appState: AppState) -> String {
        let proc = ProcessInfo.processInfo
        let metalDev = TroveMetalCapabilities.sharedDevice
        let activeIngest = WorkspaceWindowManager.shared.sharedHTTPIngestManager ?? appState.ingestManager
        let privateNames = collectPrivateFolderNames(appState: appState)
        let extraPaths = collectExtraRedactedPaths(appState: appState, ingest: activeIngest)

        let thermalText: String = {
            switch proc.thermalState {
            case .nominal: return "nominal"
            case .fair: return "fair"
            case .serious: return "serious"
            case .critical: return "critical"
            @unknown default: return "unknown"
            }
        }()

        let screenEDR: String = {
            let maxEDR = NSScreen.screens.map { Double($0.maximumExtendedDynamicRangeColorComponentValue) }.max() ?? 1.0
            return String(format: "%.2fx (%d screens)", maxEDR, NSScreen.screens.count)
        }()

        var lines: [String] = []
        lines.append("=== Trove Native Redacted Diagnostics Report ===")
        lines.append("Generated: \(dateFormatter.string(from: Date()))")
        lines.append("App Version: \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev")")
        lines.append("Safe Mode Launch: \(Self.launchedInSafeMode)")
        lines.append("Active Safe Mode: \(appState.isSafeModeActive)")
        lines.append("Crash-Loop Recovery Active: \(LaunchSentinel.shared.didTriggerCrashLoopRecovery) (recentCrashes=\(LaunchSentinel.shared.recentCrashCount))")
        lines.append("Language: \(TroveL10n.activeLanguageCode) (pref=\(TroveL10n.preference.rawValue))")
        lines.append("")
        lines.append("--- System & Hardware ---")
        lines.append("macOS: \(proc.operatingSystemVersionString)")
        lines.append("CPU Cores: \(proc.processorCount) active / \(proc.activeProcessorCount)")
        lines.append("Physical RAM: \(String(format: "%.2f GiB", Double(proc.physicalMemory) / 1_073_741_824.0))")
        lines.append("App Phys Footprint: \(String(format: "%.1f MiB", Self.currentMemoryFootprintMB()))")
        lines.append("Thermal State: \(thermalText), Low Power Mode: \(proc.isLowPowerModeEnabled)")
        if let dev = metalDev {
            lines.append("Metal Device: \(dev.name)")
            lines.append("Metal Recommended Max Working Set: \(String(format: "%.2f GiB", Double(dev.recommendedMaxWorkingSetSize) / 1_073_741_824.0))")
            lines.append("Metal Unified Memory: \(dev.hasUnifiedMemory)")
        } else {
            lines.append("Metal Device: unavailable")
        }
        lines.append("Display Max EDR: \(screenEDR)")
        lines.append("")
        lines.append("--- Library Summary (Redacted) ---")
        lines.append("Loaded: \(appState.libHandle != nil)")
        lines.append("Kind: \(appState.libraryKind.rawValue)")
        lines.append("Writable: \(appState.isWritable)")
        lines.append("Read-Only Reason: \(appState.isWritable ? "none" : appState.readOnlyReasonMessage)")
        lines.append("Sync-Safe: \(appState.syncSafeMode), Cloud Path: \(appState.isCloudSyncedPath)")
        lines.append("Sync Conflict: \(appState.hasSyncConflict) (files=\(appState.syncConflictFiles.count))")
        lines.append("In-Place Offline: \(appState.isInPlaceOfflineReadOnly), XMP Mode: \(appState.xmpMode.rawValue)")
        lines.append("Items: total=\(appState.totalItems), alive=\(appState.aliveCount), matched=\(appState.matchedTotal), missing=\(appState.missingCount), deleted=\(appState.deletedCount)")
        lines.append("Folders: \(appState.flatFolders.count) (writable=\(appState.writableFolders.count), private=\(privateNames.count))")
        lines.append("Tags: \(appState.tags.count), SmartFolders: \(appState.smartFolders.count)")
        lines.append("Layout: mode=\(appState.layoutMode.rawValue), cols=\(appState.layoutCols), cardWidth=\(Int(appState.cardWidth))")
        lines.append("")
        lines.append("--- System Ops & Services (Redacted) ---")
        lines.append("Ingest Server: \(activeIngest.serverState) (tokenRequired=\(activeIngest.tokenRequired))")
        lines.append("Watch Folders: enabled=\(activeIngest.watchEnabled), rules=\(activeIngest.watchRules.count), active=\(activeIngest.watchRules.filter(\.enabled).count)")
        lines.append("MCP 2.5: policy=\(MCPConfigManager.loadWritePolicy().rawValue), toolset=\(MCPConfigManager.loadToolset().rawValue), allowRoots=\(MCPConfigManager.loadAllowRoots().count)")
        lines.append("CoreSpotlight: enabled=\(CoreSpotlightIndexer.shared.isEnabled), indexed=\(CoreSpotlightIndexer.shared.indexedItemCount), privateExcluded=\(CoreSpotlightIndexer.shared.excludedPrivateCount)")
        lines.append("ExternalEditWatcher: enabled=\(ExternalEditWatcher.shared.isEnabled), watched=\(ExternalEditWatcher.shared.watchedAssetCount)")
        lines.append("CLI Installer: bundled=\(TroveCLIInstaller.shared.isBundledCLIAvailable), location=\(TroveCLIInstaller.shared.selectedLocation.rawValue), installed=\(TroveCLIInstaller.shared.status.isInstalledForTrove)")
        let mergedTasks = appState.mergedActivityTasks()
        lines.append("Active Background Tasks: \(mergedTasks.count) (AppNapPrevented=\(TroveBackgroundScheduler.shared.isPreventingAppNap))")
        for task in mergedTasks {
            lines.append("  - [\(task.kind.rawValue)] \(task.title): \(Int(task.fraction * 100))% (\(task.detail))")
        }
        lines.append("")
        lines.append("--- Recent Rotating Log Tail (Redacted) ---")
        let rawTail = readRecentLogs(maxBytes: 48 * 1024)
        let redactedTail = Self.redact(
            rawTail,
            libraryPath: appState.libraryPath,
            privateFolderNames: privateNames,
            extraRedactedPaths: extraPaths
        )
        lines.append(redactedTail.isEmpty ? "(no log entries yet)" : redactedTail)

        return Self.redact(
            lines.joined(separator: "\n"),
            libraryPath: appState.libraryPath,
            privateFolderNames: privateNames,
            extraRedactedPaths: extraPaths
        )
    }

    // MARK: - One-Click Redacted `.zip` Diagnostic Bundle Exporter

    @MainActor
    func exportRedactedDiagnosticsZip(
        appState: AppState,
        destinationURL: URL
    ) async throws -> RedactedDiagnosticsBundleSummary {
        let activeIngest = WorkspaceWindowManager.shared.sharedHTTPIngestManager ?? appState.ingestManager
        let privateNames = collectPrivateFolderNames(appState: appState)
        let extraPaths = collectExtraRedactedPaths(appState: appState, ingest: activeIngest)
        let reportText = buildRedactedReport(appState: appState)
        let fallbackSkippedPath = LaunchSentinel.shared.skippedLibraryPath ?? ""
        let libPath = appState.libraryPath.isEmpty ? fallbackSkippedPath : appState.libraryPath
        let libKind: LibraryKind = appState.libraryPath.isEmpty
            ? (AppState.detectLibraryKind(libPath) ?? appState.libraryKind)
            : appState.libraryKind
        let libKey = appState.currentVaultLibraryKey
        let crashLoopActive = LaunchSentinel.shared.didTriggerCrashLoopRecovery
        let recentCrashCount = LaunchSentinel.shared.recentCrashCount
        let privacyStats = await appState.computePrivacyFirewallStats()

        // Capture redacted MainActor snapshots for Watch, MCP, and preferences (zero raw paths or tokens).
        let ingestServerStatusString = "\(activeIngest.serverState)"
        let ingestPort = Int(activeIngest.activePort)
        let ingestPreferredPort = Int(activeIngest.preferredPort)
        let ingestFallbackPort = activeIngest.isFallbackPort
        let ingestTokenRequired = activeIngest.tokenRequired
        let ingestWatchEnabled = activeIngest.watchEnabled
        let ingestWatchTotal = activeIngest.watchRules.count
        let ingestWatchActive = activeIngest.watchRules.filter(\.enabled).count
        let ingestWatchMoveCount = activeIngest.watchRules.filter { $0.mode == .move }.count
        let ingestWatchCopyCount = activeIngest.watchRules.filter { $0.mode == .copy }.count
        let ingestRecentCount = activeIngest.recentIngests.count
        let ingestSessionCount = activeIngest.sessionIngestedCount
        let mcpPolicy = MCPConfigManager.loadWritePolicy().rawValue
        let mcpToolset = MCPConfigManager.loadToolset().rawValue
        let mcpAllowRootCount = MCPConfigManager.loadAllowRoots().count
        let configPayload: [String: Any] = [
            "generatedAt": dateFormatter.string(from: Date()),
            "appVersion": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev",
            "appearanceMode": appState.appearanceMode.rawValue,
            "languagePreference": appState.languagePreference.rawValue,
            "activeLanguage": TroveL10n.activeLanguageCode,
            "keepMenuBarResident": WorkspaceWindowManager.shared.keepMenuBarResident,
            "launchAtLoginStatus": "\(TroveLaunchAtLoginManager.shared.status.rawValue)",
            "updateFeedConfigured": TroveUpdateChecker.isUpdateFeedConfigured,
            "updateAutoCheckEnabled": TroveUpdateChecker.shared.autoCheckEnabled,
            "updateCheckIntervalHours": TroveUpdateChecker.shared.checkIntervalHours,
            "spotlightEnabled": CoreSpotlightIndexer.shared.isEnabled,
            "spotlightIndexedCount": CoreSpotlightIndexer.shared.indexedItemCount,
            "spotlightPrivateExcludedCount": CoreSpotlightIndexer.shared.excludedPrivateCount,
            "externalEditWatcherEnabled": ExternalEditWatcher.shared.isEnabled,
            "externalEditWatchedCount": ExternalEditWatcher.shared.watchedAssetCount,
            "vaultAutoLockMinutes": appState.privacyVault.autoLockMinutes,
            "vaultHasFolders": appState.privacyVault.hasVaultFolders(forLibraryKey: libKey),
            "layoutMode": appState.layoutMode.rawValue,
            "hdrDisplayMode": appState.displayOptions.hdrDisplayMode.rawValue,
            "syncSafeMode": appState.syncSafeMode,
            "xmpMode": appState.xmpMode.rawValue,
            "crashLoopRecoveryActive": crashLoopActive,
            "recentCrashCount": recentCrashCount,
        ]
        let configJSONData = try? JSONSerialization.data(
            withJSONObject: configPayload,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        )

        return try await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            let fmt = DateFormatter()
            fmt.locale = Locale(identifier: "en_US_POSIX")
            fmt.dateFormat = "yyyyMMdd-HHmmss"
            let stamp = fmt.string(from: Date())
            let bundleFolderName = "Trove-Diagnostics-\(stamp)"
            let stagingRoot = TrovePaths.ensureDirectory(
                TrovePaths.stateRoot().appendingPathComponent("tmp/diag-\(UUID().uuidString.prefix(8))", isDirectory: true)
            )
            defer { try? fm.removeItem(at: stagingRoot) }

            let bundleDir = stagingRoot.appendingPathComponent(bundleFolderName, isDirectory: true)
            let crashDir = bundleDir.appendingPathComponent("crash-reports", isDirectory: true)
            try fm.createDirectory(at: crashDir, withIntermediateDirectories: true)

            // 1) Redacted environment report
            try reportText.write(
                to: bundleDir.appendingPathComponent("01-environment-report.txt"),
                atomically: true,
                encoding: .utf8
            )

            // 2) SQLite read-only quick_check & WAL health report
            let sqliteHealth = Self.inspectSQLiteHealth(
                libraryPath: libPath,
                libraryKind: libKind,
                libraryKey: libKey
            )
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            if let sqliteData = try? enc.encode(sqliteHealth) {
                try sqliteData.write(to: bundleDir.appendingPathComponent("02-sqlite-health.json"), options: .atomic)
            }

            // 3) Watch & MCP 2.5 redacted status JSON
            var clientEntries: [String: Bool] = [:]
            for client in MCPClientKind.allCases {
                clientEntries[client.rawValue] = MCPConfigManager.hasTroveServerEntry(client: client)
            }
            let watchMCPDict: [String: Any] = [
                "ingest": [
                    "serverState": ingestServerStatusString,
                    "activePort": ingestPort,
                    "preferredPort": ingestPreferredPort,
                    "isFallbackPort": ingestFallbackPort,
                    "tokenRequired": ingestTokenRequired,
                    "recentIngestCount": ingestRecentCount,
                    "sessionIngestedCount": ingestSessionCount,
                ],
                "watch": [
                    "enabled": ingestWatchEnabled,
                    "ruleCount": ingestWatchTotal,
                    "activeRuleCount": ingestWatchActive,
                    "copyRuleCount": ingestWatchCopyCount,
                    "moveRuleCount": ingestWatchMoveCount,
                ],
                "mcp": [
                    "writePolicy": mcpPolicy,
                    "toolset": mcpToolset,
                    "allowRootCount": mcpAllowRootCount,
                    "configuredClients": clientEntries,
                    "privacyFirewall": [
                        "mcpHiddenFolderCount": privacyStats.mcpHiddenFolderCount,
                        "mcpHiddenAssetCount": privacyStats.mcpHiddenAssetCount,
                        "aiBlockedFolderCount": privacyStats.aiBlockedFolderCount,
                        "aiBlockedAssetCount": privacyStats.aiBlockedAssetCount,
                        "totalAliveAssets": privacyStats.totalAliveAssets,
                    ],
                ],
            ]
            let watchMCPData = try JSONSerialization.data(
                withJSONObject: watchMCPDict,
                options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            )
            if let rawStr = String(data: watchMCPData, encoding: .utf8) {
                let redactedJSON = Self.redact(
                    rawStr,
                    libraryPath: libPath,
                    privateFolderNames: privateNames,
                    extraRedactedPaths: extraPaths
                )
                try redactedJSON.write(
                    to: bundleDir.appendingPathComponent("03-ingest-watch-mcp-status.json"),
                    atomically: true,
                    encoding: .utf8
                )
            }

            // 4) Redacted rotating application logs (primary + previous rotation)
            let combinedLogs = self.readCombinedRecentLogs(maxBytesTotal: 256 * 1024)
            let redactedLogs = Self.redact(
                combinedLogs,
                libraryPath: libPath,
                privateFolderNames: privateNames,
                extraRedactedPaths: extraPaths
            )
            try (redactedLogs.isEmpty ? "(no application logs recorded yet)\n" : redactedLogs).write(
                to: bundleDir.appendingPathComponent("04-app-logs.txt"),
                atomically: true,
                encoding: .utf8
            )

            // 5) Redacted non-sensitive configuration snapshot
            if let configJSONData, let rawCfg = String(data: configJSONData, encoding: .utf8) {
                let redactedCfg = Self.redact(
                    rawCfg,
                    libraryPath: libPath,
                    privateFolderNames: privateNames,
                    extraRedactedPaths: extraPaths
                )
                try redactedCfg.write(
                    to: bundleDir.appendingPathComponent("05-redacted-config.json"),
                    atomically: true,
                    encoding: .utf8
                )
            }

            // 6) Redacted recent `Trove*.ips` / `Trove*.crash` diagnostic reports
            let crashReports = Self.collectRecentCrashReports(
                libraryPath: libPath,
                privateFolderNames: privateNames,
                extraRedactedPaths: extraPaths
            )
            if crashReports.isEmpty {
                try "No recent Trove*.ips or Trove*.crash reports found within the last 30 days.\n".write(
                    to: crashDir.appendingPathComponent("NONE.txt"),
                    atomically: true,
                    encoding: .utf8
                )
            } else {
                for report in crashReports {
                    try report.redactedContent.write(
                        to: crashDir.appendingPathComponent(report.filename),
                        atomically: true,
                        encoding: .utf8
                    )
                }
            }

            // 7) Archive staging directory into `.zip` using macOS system `/usr/bin/zip` (fallback `/usr/bin/ditto`).
            if fm.fileExists(atPath: destinationURL.path) {
                try fm.removeItem(at: destinationURL)
            }
            try Self.createZipArchive(
                sourceFolderName: bundleFolderName,
                parentDirectory: stagingRoot,
                destinationZipURL: destinationURL
            )

            let zipSize = ((try? fm.attributesOfItem(atPath: destinationURL.path))?[.size] as? NSNumber)?.int64Value ?? 0
            return RedactedDiagnosticsBundleSummary(
                zipURL: destinationURL,
                zipBytes: zipSize,
                includedCrashReportCount: crashReports.count,
                sqliteQuickCheckOK: sqliteHealth.applicable ? sqliteHealth.quickCheckOK : nil
            )
        }.value
    }

    private static func createZipArchive(
        sourceFolderName: String,
        parentDirectory: URL,
        destinationZipURL: URL
    ) throws {
        let fm = FileManager.default
        let zipExe = "/usr/bin/zip"
        if fm.isExecutableFile(atPath: zipExe) {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: zipExe)
            proc.currentDirectoryURL = parentDirectory
            proc.arguments = ["-r", "-q", destinationZipURL.path, sourceFolderName]
            let errPipe = Pipe()
            proc.standardOutput = Pipe()
            proc.standardError = errPipe
            try proc.run()
            proc.waitUntilExit()
            if proc.terminationStatus == 0 && fm.fileExists(atPath: destinationZipURL.path) {
                return
            }
        }

        // Built-in macOS fallback: `/usr/bin/ditto -c -k --keepParent`
        let srcURL = parentDirectory.appendingPathComponent(sourceFolderName, isDirectory: true)
        let ditto = Process()
        ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        ditto.arguments = ["-c", "-k", "--sequesterRsrc", "--keepParent", srcURL.path, destinationZipURL.path]
        let errPipe = Pipe()
        ditto.standardOutput = Pipe()
        ditto.standardError = errPipe
        try ditto.run()
        ditto.waitUntilExit()
        guard ditto.terminationStatus == 0 && fm.fileExists(atPath: destinationZipURL.path) else {
            let errText = String(data: (try? errPipe.fileHandleForReading.readToEnd()) ?? Data(), encoding: .utf8) ?? ""
            throw NSError(
                domain: "TroveDiagnostics",
                code: Int(ditto.terminationStatus),
                userInfo: [NSLocalizedDescriptionKey: errText.isEmpty ? "创建诊断 ZIP 归档失败" : errText]
            )
        }
    }

    @MainActor
    private func collectPrivateFolderNames(appState: AppState) -> [String] {
        let libKey = appState.currentVaultLibraryKey
        let vaultIds = appState.privacyVault.allVaultFolderIds(folderTree: appState.folderTree, libraryKey: libKey)
        return appState.flatFolders.compactMap { folder in
            let isRestricted = (appState.folderPrivacy[folder.id]?.isRestricted == true) || vaultIds.contains(folder.id)
            return isRestricted ? folder.name : nil
        }
    }

    @MainActor
    private func collectExtraRedactedPaths(appState: AppState, ingest: IngestManager) -> [String] {
        var paths: [String] = []
        for rec in appState.recentLibraries where !rec.path.isEmpty {
            paths.append(rec.path)
        }
        for rule in ingest.watchRules where !rule.dir.isEmpty {
            paths.append(rule.dir)
        }
        for root in MCPConfigManager.loadAllowRoots() where !root.isEmpty {
            paths.append(root)
        }
        if !ingest.authToken.isEmpty {
            paths.append(ingest.authToken)
        }
        return paths
    }

    private func readRecentLogs(maxBytes: Int) -> String {
        let url = Self.primaryLogURL()
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return "" }
        let slice: Data = data.count > maxBytes ? data.suffix(maxBytes) : data
        return String(data: slice, encoding: .utf8) ?? ""
    }

    private func readCombinedRecentLogs(maxBytesTotal: Int) -> String {
        let dir = Self.logsDir()
        let prevURL = dir.appendingPathComponent("trove.1.log")
        let curURL = Self.primaryLogURL()
        var parts: [String] = []
        let halfBudget = max(16 * 1024, maxBytesTotal / 2)
        if let prevData = try? Data(contentsOf: prevURL), !prevData.isEmpty {
            let slice = prevData.count > halfBudget ? prevData.suffix(halfBudget) : prevData
            if let s = String(data: slice, encoding: .utf8), !s.isEmpty {
                parts.append("=== trove.1.log (tail) ===\n" + s)
            }
        }
        if let curData = try? Data(contentsOf: curURL), !curData.isEmpty {
            let slice = curData.count > halfBudget ? curData.suffix(halfBudget) : curData
            if let s = String(data: slice, encoding: .utf8), !s.isEmpty {
                parts.append("=== trove.log (tail) ===\n" + s)
            }
        }
        return parts.joined(separator: "\n\n")
    }

    @MainActor
    func presentExportDiagnosticsPanel(appState: AppState) {
        log("User initiated redacted .zip diagnostics export", level: .info, category: .app)

        let panel = NSSavePanel()
        panel.title = TroveL10n.t("menu.export_diagnostics", fallback: "导出脱敏诊断包…")
        panel.message = TroveL10n.t(
            "diag.panel.message",
            fallback: "包含脱敏环境配置、近期崩溃日志、SQLite/WAL 体检及采集/MCP 状态；已自动剔除用户目录、资源库路径、私密文件夹名与访问令牌。"
        )
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyyMMdd-HHmmss"
        panel.nameFieldStringValue = "Trove-Diagnostics-\(fmt.string(from: Date())).zip"
        panel.allowedContentTypes = [.zip]
        panel.canCreateDirectories = true

        guard panel.runModal() == .OK, let rawDst = panel.url else { return }
        let dst: URL = rawDst.pathExtension.lowercased() == "zip"
            ? rawDst
            : rawDst.appendingPathExtension("zip")

        appState.showToast(TroveL10n.t("diag.toast.exporting", fallback: "正在生成脱敏诊断包 (.zip)…"))
        Task { @MainActor [weak appState] in
            guard let appState else { return }
            do {
                let summary = try await self.exportRedactedDiagnosticsZip(appState: appState, destinationURL: dst)
                let sizeLabel = TroveFormat.formatStorageBytes(summary.zipBytes)
                appState.showToast(
                    TroveL10n.f(
                        "diag.toast.exported_zip",
                        fallback: "已导出脱敏诊断包：%@（%@）",
                        dst.lastPathComponent,
                        sizeLabel
                    ),
                    severity: .success,
                    viewActionTitle: TroveL10n.t("diag.action.reveal", fallback: "定位文件")
                ) {
                    NSWorkspace.shared.activateFileViewerSelecting([dst])
                }
            } catch {
                appState.showToast(
                    TroveL10n.f("diag.toast.export_failed", fallback: "导出诊断包失败：%@", error.localizedDescription),
                    severity: .warning
                )
            }
        }
    }
}
