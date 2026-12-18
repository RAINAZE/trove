import Foundation
import SQLite3

/// Crash-loop detector & out-of-library Safe Recovery Capsule coordinator (`STATE_DIR/tmp/launch_sentinel`).
///
/// Lifecycle:
/// 1. At launch (`applicationDidFinishLaunching`), `recordLaunchStart(lastLibraryPath:)` records a pending launch
///    timestamp inside `STATE_DIR/tmp/launch_sentinel`.
/// 2. After the first window frame renders and remains stable for 5 seconds, `scheduleStableClearance()` removes
///    the sentinel file. Clean exits (`applicationWillTerminate`) also remove the sentinel so deliberate quick quits
///    never falsely count as crashes.
/// 3. If 2 uncleared launches accumulate within a 60-second window, the 3rd launch activates crash-loop recovery:
///    Trove enters Safe Mode (skipping automatic library opening and pausing HTTP/Watch startup) and presents
///    `LaunchRecoveryCapsuleView` with SQLite health check, hot backup restore, and redacted diagnostics export.
@MainActor
final class LaunchSentinel: ObservableObject {
    static let shared = LaunchSentinel()

    nonisolated static let defaultCrashWindowSeconds: TimeInterval = 60.0
    nonisolated static let defaultCrashThreshold: Int = 2
    nonisolated static let defaultStableClearanceSeconds: TimeInterval = 5.0

    struct SentinelPayload: Codable, Equatable, Sendable {
        var pendingLaunchAt: Double?
        var recentCrashTimestamps: [Double]
        var lastLibraryPath: String?
    }

    struct EvaluationResult: Equatable, Sendable {
        let triggeredRecovery: Bool
        let recentCrashCount: Int
        let nextPayload: SentinelPayload
    }

    struct RecoveryBackupEntry: Identifiable, Equatable, Sendable {
        var id: String { url.path }
        let url: URL
        let fileName: String
        let sourceCategory: String
        let sizeBytes: Int64
        let modifiedAt: Date
        let matchesTargetLibrary: Bool
    }

    struct RestoreOutcome: Equatable, Sendable {
        let restoredCatalogURL: URL
        let safetyBackupURL: URL?
        let postRestoreHealth: TroveDiagnostics.SQLiteHealthSnapshot
    }

    enum RecoveryError: LocalizedError, Sendable {
        case unsupportedLibraryKind
        case catalogPathNotFound
        case backupFileMissing
        case backupIntegrityFailed(String)
        case restoreFailed(String)

        var errorDescription: String? {
            switch self {
            case .unsupportedLibraryKind:
                return TroveL10n.t(
                    "recovery.error.unsupported_kind",
                    fallback: "仅支持对 .trovelib 原生库或原位工作区索引执行 SQLite 热备恢复。"
                )
            case .catalogPathNotFound:
                return TroveL10n.t(
                    "recovery.error.catalog_not_found",
                    fallback: "未找到该资源库对应的 catalog.sqlite 目录文件路径。"
                )
            case .backupFileMissing:
                return TroveL10n.t(
                    "recovery.error.backup_missing",
                    fallback: "所选热备文件不存在或已不可读。"
                )
            case .backupIntegrityFailed(let detail):
                return TroveL10n.f(
                    "recovery.error.backup_corrupt",
                    fallback: "热备文件未通过 SQLite 完整性校验，已中止恢复：%@",
                    detail
                )
            case .restoreFailed(let detail):
                return TroveL10n.f(
                    "recovery.error.restore_failed",
                    fallback: "恢复热备失败：%@",
                    detail
                )
            }
        }
    }

    @Published var didTriggerCrashLoopRecovery: Bool = false
    @Published var isRecoverySheetPresented: Bool = false
    @Published var recentCrashCount: Int = 0
    @Published var skippedLibraryPath: String? = nil
    @Published var sentinelActive: Bool = false

    private var stableClearWorkItem: DispatchWorkItem?
    private var hasRecordedLaunch: Bool = false

    private init() {}

    nonisolated static func sentinelFileURL() -> URL {
        TrovePaths.stateRoot()
            .appendingPathComponent("tmp", isDirectory: true)
            .appendingPathComponent("launch_sentinel")
    }

    nonisolated static var isDisabledForAutomatedRun: Bool {
        let env = ProcessInfo.processInfo.environment
        if env["TROVE_DISABLE_LAUNCH_SENTINEL"] == "1" {
            return true
        }
        #if TROVE_VERIFY
        let args = CommandLine.arguments
        if args.contains("--e2e-suite") || args.contains("--live-ui-test") || args.contains("--scale-500k-stress") {
            return true
        }
        #endif
        return false
    }

    /// Pure deterministic crash-loop evaluator (suitable for unit tests and startup execution).
    nonisolated static func evaluateLaunchState(
        existing: SentinelPayload?,
        now: TimeInterval,
        windowSeconds: TimeInterval = LaunchSentinel.defaultCrashWindowSeconds,
        crashThreshold: Int = LaunchSentinel.defaultCrashThreshold,
        lastLibraryPath: String?
    ) -> EvaluationResult {
        var crashes = existing?.recentCrashTimestamps ?? []
        if let priorPending = existing?.pendingLaunchAt {
            crashes.append(priorPending)
        }
        crashes = crashes
            .filter { ts in
                ts <= now + 5.0 && (now - ts) <= windowSeconds
            }
            .sorted()

        let resolvedLibPath: String? = {
            if let lp = lastLibraryPath?.trimmingCharacters(in: .whitespacesAndNewlines), !lp.isEmpty {
                return lp
            }
            if let prev = existing?.lastLibraryPath?.trimmingCharacters(in: .whitespacesAndNewlines), !prev.isEmpty {
                return prev
            }
            return nil
        }()

        if crashes.count >= crashThreshold {
            let next = SentinelPayload(
                pendingLaunchAt: nil,
                recentCrashTimestamps: crashes,
                lastLibraryPath: resolvedLibPath
            )
            return EvaluationResult(
                triggeredRecovery: true,
                recentCrashCount: crashes.count,
                nextPayload: next
            )
        }

        let next = SentinelPayload(
            pendingLaunchAt: now,
            recentCrashTimestamps: crashes,
            lastLibraryPath: resolvedLibPath
        )
        return EvaluationResult(
            triggeredRecovery: false,
            recentCrashCount: crashes.count,
            nextPayload: next
        )
    }

    /// Records the start of a launch session. Returns `true` if 2 crashes occurred within 60 s and
    /// crash-loop recovery must take over this 3rd launch.
    @discardableResult
    func recordLaunchStart(
        lastLibraryPath: String?,
        now: TimeInterval = Date().timeIntervalSince1970
    ) -> Bool {
        guard !hasRecordedLaunch else { return didTriggerCrashLoopRecovery }
        hasRecordedLaunch = true

        if Self.isDisabledForAutomatedRun {
            return false
        }

        let url = Self.sentinelFileURL()
        let existing = Self.readPayload(from: url)
        let eval = Self.evaluateLaunchState(
            existing: existing,
            now: now,
            lastLibraryPath: lastLibraryPath
        )

        Self.writePayload(eval.nextPayload, to: url)

        self.recentCrashCount = eval.recentCrashCount
        self.skippedLibraryPath = eval.nextPayload.lastLibraryPath
        self.didTriggerCrashLoopRecovery = eval.triggeredRecovery
        self.sentinelActive = (eval.nextPayload.pendingLaunchAt != nil)

        if eval.triggeredRecovery {
            self.isRecoverySheetPresented = true
            TroveDiagnostics.shared.log(
                "LaunchSentinel detected crash-loop (\(eval.recentCrashCount) crashes within \(Int(Self.defaultCrashWindowSeconds))s); entering Safe Recovery Capsule and skipping auto-open library.",
                level: .warning,
                category: .app
            )
        } else {
            TroveDiagnostics.shared.log(
                "LaunchSentinel armed (recentCrashes=\(eval.recentCrashCount)); will clear after \(Int(Self.defaultStableClearanceSeconds))s of stable execution.",
                level: .debug,
                category: .app
            )
        }

        return eval.triggeredRecovery
    }

    /// Schedules sentinel clearance after the first window frame renders and remains stable for `delaySeconds` (default 5 s).
    func scheduleStableClearance(delaySeconds: TimeInterval = LaunchSentinel.defaultStableClearanceSeconds) {
        guard !Self.isDisabledForAutomatedRun else { return }
        guard !didTriggerCrashLoopRecovery, sentinelActive else { return }

        stableClearWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                self?.clearSentinel(reason: "stable-5s")
            }
        }
        stableClearWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.5, delaySeconds), execute: item)
    }

    /// Removes the pending launch sentinel on graceful termination so deliberate quick quits never count as crashes.
    func markCleanTermination() {
        stableClearWorkItem?.cancel()
        stableClearWorkItem = nil
        guard !didTriggerCrashLoopRecovery else { return }
        clearSentinel(reason: "clean-termination")
    }

    /// Dismisses crash-loop recovery state and deletes the sentinel file (used when user chooses to exit recovery
    /// or attempt a normal library open).
    func clearRecoveryAndSentinel() {
        stableClearWorkItem?.cancel()
        stableClearWorkItem = nil
        didTriggerCrashLoopRecovery = false
        isRecoverySheetPresented = false
        recentCrashCount = 0
        clearSentinel(reason: "recovery-cleared")
    }

    /// Manually opens the Safe Recovery Capsule sheet (e.g., from Safe Mode banner).
    func presentRecoveryCapsule(libraryPath: String? = nil) {
        if let lp = libraryPath?.trimmingCharacters(in: .whitespacesAndNewlines), !lp.isEmpty {
            skippedLibraryPath = lp
        }
        isRecoverySheetPresented = true
    }

    private func clearSentinel(reason: String) {
        let url = Self.sentinelFileURL()
        let fm = FileManager.default
        if fm.fileExists(atPath: url.path) {
            try? fm.removeItem(at: url)
        }
        sentinelActive = false
        TroveDiagnostics.shared.log(
            "LaunchSentinel cleared (reason=\(reason)).",
            level: .debug,
            category: .app
        )
    }

    nonisolated private static func readPayload(from url: URL) -> SentinelPayload? {
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return nil }
        return try? JSONDecoder().decode(SentinelPayload.self, from: data)
    }

    nonisolated private static func writePayload(_ payload: SentinelPayload, to url: URL) {
        let dir = url.deletingLastPathComponent()
        _ = TrovePaths.ensureDirectory(dir)
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        if let data = try? enc.encode(payload) {
            try? data.write(to: url, options: .atomic)
        }
    }

    // MARK: - Out-of-Library Hot Backup Discovery & Safe Restore

    /// Scans `STATE_DIR/backups/` and `STATE_DIR/snapshots/` for recent SQLite hot backups.
    nonisolated static func discoverRecentHotBackups(
        forLibraryPath libraryPath: String? = nil,
        limit: Int = 12
    ) -> [RecoveryBackupEntry] {
        let fm = FileManager.default
        let stateRoot = TrovePaths.stateRoot()
        let searchRoots: [(url: URL, category: String)] = [
            (stateRoot.appendingPathComponent("backups", isDirectory: true), "backups"),
            (stateRoot.appendingPathComponent("snapshots", isDirectory: true), "snapshots"),
        ]

        let targetHintTokens: [String] = {
            guard let lp = libraryPath, !lp.isEmpty else { return [] }
            let url = URL(fileURLWithPath: lp)
            var tokens: [String] = []
            let stem = url.deletingPathExtension().lastPathComponent.lowercased()
            if stem.count >= 2 { tokens.append(stem) }
            // Check manifest.json library_id for .trovelib packages
            let manifestURL = url.appendingPathComponent("manifest.json")
            if let data = try? Data(contentsOf: manifestURL),
               let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
               let libId = (obj["library_id"] as? String) ?? (obj["libraryId"] as? String),
               !libId.isEmpty
            {
                tokens.append(libId.lowercased())
            }
            return tokens
        }()

        var entries: [RecoveryBackupEntry] = []
        var seenPaths = Set<String>()

        for root in searchRoots {
            guard fm.fileExists(atPath: root.url.path) else { continue }
            guard let enumerator = fm.enumerator(
                at: root.url,
                includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles]
            ) else { continue }

            for case let fileURL as URL in enumerator {
                let relDepth = fileURL.pathComponents.count - root.url.pathComponents.count
                if relDepth > 3 {
                    enumerator.skipDescendants()
                    continue
                }
                let ext = fileURL.pathExtension.lowercased()
                guard ext == "sqlite" || ext == "sqlite3" || ext == "db" else { continue }
                let rv = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey])
                guard rv?.isRegularFile == true else { continue }

                let canon = fileURL.standardizedFileURL.path
                guard seenPaths.insert(canon).inserted else { continue }

                let sizeBytes = Int64(rv?.fileSize ?? 0)
                guard sizeBytes > 0 else { continue }
                let modDate = rv?.contentModificationDate ?? Date.distantPast
                let lowerPath = canon.lowercased()
                let matchesTarget = !targetHintTokens.isEmpty
                    && targetHintTokens.contains { lowerPath.contains($0) }

                entries.append(
                    RecoveryBackupEntry(
                        url: fileURL.standardizedFileURL,
                        fileName: fileURL.lastPathComponent,
                        sourceCategory: root.category,
                        sizeBytes: sizeBytes,
                        modifiedAt: modDate,
                        matchesTargetLibrary: matchesTarget
                    )
                )
            }
        }

        entries.sort { lhs, rhs in
            if lhs.matchesTargetLibrary != rhs.matchesTargetLibrary {
                return lhs.matchesTargetLibrary
            }
            if lhs.modifiedAt != rhs.modifiedAt {
                return lhs.modifiedAt > rhs.modifiedAt
            }
            return lhs.fileName < rhs.fileName
        }

        return Array(entries.prefix(max(1, limit)))
    }

    /// Safely restores a verified SQLite hot backup into the target library's `catalog.sqlite`.
    /// Always verifies backup integrity first and preserves a pre-restore copy in `STATE_DIR/backups/`.
    nonisolated static func restoreHotBackup(
        _ backupURL: URL,
        toLibraryPath libraryPath: String,
        libraryKind: LibraryKind,
        libraryKey: String?
    ) -> Result<RestoreOutcome, RecoveryError> {
        guard libraryKind == .troveManaged || libraryKind == .inPlaceFolder else {
            return .failure(.unsupportedLibraryKind)
        }
        let fm = FileManager.default
        guard fm.fileExists(atPath: backupURL.path) else {
            return .failure(.backupFileMissing)
        }
        guard let targetCatalogURL = TroveDiagnostics.resolveCatalogSQLiteURL(
            libraryPath: libraryPath,
            libraryKind: libraryKind,
            libraryKey: libraryKey
        ) else {
            return .failure(.catalogPathNotFound)
        }

        // 1. Validate source backup via read-only SQLite quick_check before touching target.
        if let err = verifySQLiteFileQuickCheck(at: backupURL) {
            return .failure(.backupIntegrityFailed(err))
        }

        // 2. Preserve existing catalog.sqlite as a safety backup under STATE_DIR/backups/.
        var safetyURL: URL? = nil
        if fm.fileExists(atPath: targetCatalogURL.path) {
            let backupsDir = TrovePaths.ensureDirectory(
                TrovePaths.stateRoot().appendingPathComponent("backups", isDirectory: true)
            )
            let fmt = DateFormatter()
            fmt.locale = Locale(identifier: "en_US_POSIX")
            fmt.dateFormat = "yyyyMMdd-HHmmss"
            let stamp = fmt.string(from: Date())
            let safetyDst = backupsDir.appendingPathComponent("pre-restore-\(stamp)-catalog.sqlite")
            do {
                if fm.fileExists(atPath: safetyDst.path) {
                    try fm.removeItem(at: safetyDst)
                }
                try fm.copyItem(at: targetCatalogURL, to: safetyDst)
                safetyURL = safetyDst
            } catch {
                return .failure(.restoreFailed(error.localizedDescription))
            }
        }

        // 3. Stage copy next to target and replace atomically, removing stale -wal / -shm files.
        let parentDir = targetCatalogURL.deletingLastPathComponent()
        _ = TrovePaths.ensureDirectory(parentDir)
        let stagedURL = parentDir.appendingPathComponent(".catalog-restore-\(UUID().uuidString.prefix(8)).sqlite")
        do {
            try fm.copyItem(at: backupURL, to: stagedURL)
            for suffix in ["-wal", "-shm"] {
                let sidecar = URL(fileURLWithPath: targetCatalogURL.path + suffix)
                if fm.fileExists(atPath: sidecar.path) {
                    try? fm.removeItem(at: sidecar)
                }
            }
            if fm.fileExists(atPath: targetCatalogURL.path) {
                _ = try fm.replaceItemAt(targetCatalogURL, withItemAt: stagedURL)
            } else {
                try fm.moveItem(at: stagedURL, to: targetCatalogURL)
            }
        } catch {
            try? fm.removeItem(at: stagedURL)
            return .failure(.restoreFailed(error.localizedDescription))
        }

        let health = TroveDiagnostics.inspectSQLiteHealth(
            libraryPath: libraryPath,
            libraryKind: libraryKind,
            libraryKey: libraryKey
        )
        return .success(
            RestoreOutcome(
                restoredCatalogURL: targetCatalogURL,
                safetyBackupURL: safetyURL,
                postRestoreHealth: health
            )
        )
    }

    nonisolated private static func verifySQLiteFileQuickCheck(at url: URL) -> String? {
        var db: OpaquePointer?
        let rc = sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil)
        guard rc == SQLITE_OK, let handle = db else {
            let msg = db.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "sqlite3_open_v2 error (\(rc))"
            if let db { sqlite3_close(db) }
            return msg
        }
        defer { sqlite3_close(handle) }
        sqlite3_busy_timeout(handle, 1500)

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "PRAGMA quick_check(10);", -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return String(cString: sqlite3_errmsg(handle))
        }
        defer { sqlite3_finalize(stmt) }
        var rows: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let cstr = sqlite3_column_text(stmt, 0) {
                rows.append(String(cString: cstr))
            }
        }
        guard !rows.isEmpty, rows.allSatisfy({ $0.lowercased() == "ok" }) else {
            return rows.isEmpty ? "empty quick_check output" : rows.joined(separator: "; ")
        }
        return nil
    }
}
