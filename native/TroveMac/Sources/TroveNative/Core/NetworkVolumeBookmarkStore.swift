import Darwin
import Foundation

/// Lightweight, non-blocking metadata probed from `URLResourceValues` and `statfs(2)`
/// for a candidate or open library path. Never reads file contents and never returns credentials.
struct NetworkVolumeProbeInfo: Equatable, Sendable {
    let isLocal: Bool
    let isNetworkVolume: Bool
    let volumeName: String?
    /// Sanitized remount URL (e.g. `smb://nas.local/Photos`) — never contains username or password.
    let remountURLString: String?
    /// Human-friendly server/share label (e.g. `nas.local/Photos` or volume name).
    let serverDisplayName: String?
    let fsType: String?
    let mountPoint: String?
    /// Relative subpath of the probed directory beneath `mountPoint`, if nested inside a share.
    let mountSubpath: String?

    static let localDefault = NetworkVolumeProbeInfo(
        isLocal: true,
        isNetworkVolume: false,
        volumeName: nil,
        remountURLString: nil,
        serverDisplayName: nil,
        fsType: nil,
        mountPoint: nil,
        mountSubpath: nil
    )
}

/// Persisted remount metadata for a network-backed library, stored in `STATE_DIR/network-bookmarks.json`.
/// Strictly zero-credential: `remountURL` and `serverDisplayName` are always stripped of `user[:pass]@`.
struct NetworkVolumeBookmarkRecord: Codable, Equatable, Sendable {
    let libraryId: String
    let libraryPath: String
    let volumeName: String?
    /// Sanitized network URL without credentials (e.g. `smb://nas.local/Photos`).
    let remountURL: String?
    let serverDisplayName: String?
    let fsType: String?
    let mountSubpath: String?
    /// Base64-encoded macOS URL bookmark data (security-scoped when available, standard fallback on CLT).
    /// macOS bookmark blobs do not embed plaintext passwords; credentials remain exclusively in Keychain.
    let bookmarkDataBase64: String?
    let updatedAtMs: Int64

    var bookmarkData: Data? {
        guard let b64 = bookmarkDataBase64, !b64.isEmpty else { return nil }
        return Data(base64Encoded: b64)
    }
}

/// Thread-safe persistence store for network volume remount bookmarks under `STATE_DIR/network-bookmarks.json`.
/// Excluded from Time Machine backups; honors `TROVE_STATE_DIR` dynamically for isolated tests and probes.
final class NetworkVolumeBookmarkStore: @unchecked Sendable {
    static let shared = NetworkVolumeBookmarkStore()

    private static let networkFsTypes: Set<String> = [
        "smbfs",
        "nfs",
        "afpfs",
        "webdav",
        "cifs",
        "osxfuse",
        "macfuse",
    ]

    private static let allowedRemountSchemes: Set<String> = [
        "smb",
        "cifs",
        "nfs",
        "afp",
        "webdav",
        "webdavs",
        "http",
        "https",
    ]

    private struct StoreEnvelope: Codable {
        var version: Int = 1
        var records: [String: NetworkVolumeBookmarkRecord] = [:]
    }

    private let lock = NSLock()
    private let overrideFileURL: URL?

    init(fileURL: URL? = nil) {
        self.overrideFileURL = fileURL?.standardizedFileURL
    }

    static func defaultStoreFileURL() -> URL {
        TrovePaths.stateRoot().appendingPathComponent("network-bookmarks.json")
    }

    var fileURL: URL {
        overrideFileURL ?? Self.defaultStoreFileURL()
    }

    // MARK: - Volume Probing & URL Sanitization (Zero Credentials)

    /// Strips any `user[:pass]@`, query string, or fragment from a network remount URL,
    /// lowercases scheme & host, and trims trailing slashes so no credentials ever touch disk.
    static func sanitizeRemountURL(_ url: URL) -> String? {
        sanitizeRemountURLString(url.absoluteString)
    }

    static func sanitizeRemountURLString(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // Support POSIX/statfs `//user:pass@host/share` notation by prepending `smb:` when scheme is absent.
        let candidate: String
        if trimmed.hasPrefix("//") {
            candidate = "smb:" + trimmed
        } else {
            candidate = trimmed
        }

        guard var comps = URLComponents(string: candidate) else { return nil }
        guard let rawScheme = comps.scheme?.lowercased(),
              allowedRemountSchemes.contains(rawScheme),
              let rawHost = comps.host?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawHost.isEmpty
        else {
            return nil
        }

        comps.scheme = rawScheme
        comps.user = nil
        comps.password = nil
        comps.host = rawHost.lowercased()
        comps.query = nil
        comps.fragment = nil

        var cleanPath = comps.percentEncodedPath
        while cleanPath.count > 1 && cleanPath.hasSuffix("/") {
            cleanPath.removeLast()
        }
        comps.percentEncodedPath = cleanPath

        guard let sanitized = comps.string, !sanitized.isEmpty else { return nil }
        return sanitized
    }

    /// Derives a concise, credential-free display name (`host/share` or `volumeName`) for UI badges & banners.
    static func formatServerDisplayName(sanitizedRemountURL: String?, volumeName: String?) -> String? {
        if let sanitizedRemountURL,
           let comps = URLComponents(string: sanitizedRemountURL),
           let host = comps.host, !host.isEmpty
        {
            let path = comps.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if !path.isEmpty {
                return "\(host)/\(path)"
            }
            if let volumeName, !volumeName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return "\(host)/\(volumeName.trimmingCharacters(in: .whitespacesAndNewlines))"
            }
            return host
        }
        if let volumeName {
            let t = volumeName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty { return t }
        }
        return nil
    }

    /// Probes whether `url` resides on a non-local / network volume using `URLResourceValues`
    /// (`volumeIsLocal`, `volumeURLForRemounting`, `volumeName`, `volumeURL`) plus `statfs(2)` fallback.
    static func probeVolume(at url: URL) -> NetworkVolumeProbeInfo {
        let stdURL = url.standardizedFileURL
        let keys: Set<URLResourceKey> = [
            .volumeIsLocalKey,
            .volumeURLForRemountingKey,
            .volumeNameKey,
            .volumeURLKey,
        ]
        let resourceValues = try? stdURL.resourceValues(forKeys: keys)

        var fsType: String? = nil
        var statfsMountPoint: String? = nil
        var statfsMountFrom: String? = nil
        var statfsIsLocal: Bool? = nil

        var st = statfs()
        if statfs(stdURL.path, &st) == 0 {
            fsType = withUnsafePointer(to: &st.f_fstypename) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(MFSTYPENAMELEN)) {
                    String(cString: $0).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                }
            }
            statfsMountPoint = withUnsafePointer(to: &st.f_mntonname) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) {
                    String(cString: $0)
                }
            }
            statfsMountFrom = withUnsafePointer(to: &st.f_mntfromname) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) {
                    String(cString: $0)
                }
            }
            statfsIsLocal = (st.f_flags & UInt32(MNT_LOCAL)) != 0
        }

        let fsIsKnownNetwork = fsType.map { networkFsTypes.contains($0) } ?? false
        let isLocal: Bool
        if let rvLocal = resourceValues?.volumeIsLocal {
            isLocal = rvLocal && !fsIsKnownNetwork
        } else if let stLocal = statfsIsLocal {
            isLocal = stLocal && !fsIsKnownNetwork
        } else {
            isLocal = !fsIsKnownNetwork
        }
        let isNetwork = !isLocal

        let volumeName = resourceValues?.volumeName
        let mountPoint = resourceValues?.volume?.standardizedFileURL.path ?? statfsMountPoint

        var remountURLStr: String? = nil
        if let rawRemount = resourceValues?.volumeURLForRemounting {
            remountURLStr = sanitizeRemountURL(rawRemount)
        }
        if remountURLStr == nil, isNetwork, let from = statfsMountFrom, !from.isEmpty {
            if from.contains("://") || from.hasPrefix("//") {
                remountURLStr = sanitizeRemountURLString(from)
            } else if fsType == "nfs", let colonIdx = from.firstIndex(of: ":") {
                let host = String(from[..<colonIdx])
                let exportPath = String(from[from.index(after: colonIdx)...])
                if !host.isEmpty {
                    let normalizedExport = exportPath.hasPrefix("/") ? exportPath : "/\(exportPath)"
                    remountURLStr = sanitizeRemountURLString("nfs://\(host)\(normalizedExport)")
                }
            }
        }

        var mountSubpath: String? = nil
        if let mp = mountPoint, !mp.isEmpty {
            let normMP = mp.count > 1 && mp.hasSuffix("/") ? String(mp.dropLast()) : mp
            let normPath = stdURL.path.count > 1 && stdURL.path.hasSuffix("/")
                ? String(stdURL.path.dropLast())
                : stdURL.path
            if normPath.hasPrefix(normMP + "/") {
                let rel = String(normPath.dropFirst(normMP.count + 1))
                if !rel.isEmpty {
                    mountSubpath = rel
                }
            }
        }

        let serverDisplay = isNetwork
            ? formatServerDisplayName(sanitizedRemountURL: remountURLStr, volumeName: volumeName)
            : nil

        return NetworkVolumeProbeInfo(
            isLocal: isLocal,
            isNetworkVolume: isNetwork,
            volumeName: volumeName,
            remountURLString: remountURLStr,
            serverDisplayName: serverDisplay,
            fsType: fsType,
            mountPoint: mountPoint,
            mountSubpath: mountSubpath
        )
    }

    // MARK: - Persistence CRUD

    /// Inspects `libraryURL` and records a credential-free remount bookmark if the path is on a network volume.
    @discardableResult
    func recordIfNetworkVolume(libraryId: String, libraryURL: URL, probe: NetworkVolumeProbeInfo) -> NetworkVolumeBookmarkRecord? {
        let trimmedId = libraryId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedId.isEmpty else { return nil }
        let stdURL = libraryURL.standardizedFileURL
        guard probe.isNetworkVolume else { return nil }

        let bookmarkBase64 = Self.createBookmarkBase64(for: stdURL)
        let record = NetworkVolumeBookmarkRecord(
            libraryId: trimmedId,
            libraryPath: stdURL.path,
            volumeName: probe.volumeName,
            remountURL: probe.remountURLString,
            serverDisplayName: probe.serverDisplayName,
            fsType: probe.fsType,
            mountSubpath: probe.mountSubpath,
            bookmarkDataBase64: bookmarkBase64,
            updatedAtMs: Int64(Date().timeIntervalSince1970 * 1000.0)
        )
        upsert(record)
        return record
    }

    /// Sanitizes and persists `record` keyed by `libraryId`. Any credential embedded in `record.remountURL`
    /// is unconditionally stripped before saving.
    func upsert(_ record: NetworkVolumeBookmarkRecord) {
        let trimmedId = record.libraryId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedId.isEmpty else { return }

        let sanitizedURL = record.remountURL.flatMap { Self.sanitizeRemountURLString($0) }
        let sanitizedDisplay = Self.formatServerDisplayName(
            sanitizedRemountURL: sanitizedURL,
            volumeName: record.volumeName
        ) ?? record.serverDisplayName
        let cleanRecord = NetworkVolumeBookmarkRecord(
            libraryId: trimmedId,
            libraryPath: URL(fileURLWithPath: record.libraryPath).standardizedFileURL.path,
            volumeName: record.volumeName,
            remountURL: sanitizedURL,
            serverDisplayName: sanitizedDisplay,
            fsType: record.fsType,
            mountSubpath: record.mountSubpath,
            bookmarkDataBase64: record.bookmarkDataBase64,
            updatedAtMs: record.updatedAtMs
        )

        lock.withLock {
            var env = loadEnvelopeLocked()
            env.records[trimmedId] = cleanRecord
            saveEnvelopeLocked(env)
        }
    }

    func record(forLibraryId libraryId: String) -> NetworkVolumeBookmarkRecord? {
        let trimmedId = libraryId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedId.isEmpty else { return nil }
        return lock.withLock {
            loadEnvelopeLocked().records[trimmedId]
        }
    }

    func record(forLibraryPath libraryPath: String) -> NetworkVolumeBookmarkRecord? {
        let trimmed = libraryPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let normTarget = Self.normalizePathForLookup(trimmed)
        return lock.withLock {
            let env = loadEnvelopeLocked()
            return env.records.values.first {
                Self.normalizePathForLookup($0.libraryPath) == normTarget
            }
        }
    }

    func allRecords() -> [NetworkVolumeBookmarkRecord] {
        lock.withLock {
            Array(loadEnvelopeLocked().records.values)
                .sorted { $0.updatedAtMs > $1.updatedAtMs }
        }
    }

    func remove(libraryId: String) {
        let trimmedId = libraryId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedId.isEmpty else { return }
        lock.withLock {
            var env = loadEnvelopeLocked()
            guard env.records.removeValue(forKey: trimmedId) != nil else { return }
            saveEnvelopeLocked(env)
        }
    }

    // MARK: - Private Helpers

    private static func createBookmarkBase64(for url: URL) -> String? {
        if let scoped = try? url.bookmarkData(
            options: [.withSecurityScope],
            includingResourceValuesForKeys: [.volumeNameKey],
            relativeTo: nil
        ) {
            return scoped.base64EncodedString()
        }
        if let plain = try? url.bookmarkData(
            options: [],
            includingResourceValuesForKeys: [.volumeNameKey],
            relativeTo: nil
        ) {
            return plain.base64EncodedString()
        }
        return nil
    }

    private static func normalizePathForLookup(_ raw: String) -> String {
        let std = URL(fileURLWithPath: raw).standardizedFileURL.path.precomposedStringWithCanonicalMapping
        if std.count > 1 && std.hasSuffix("/") {
            return String(std.dropLast())
        }
        return std
    }

    private func loadEnvelopeLocked() -> StoreEnvelope {
        let target = fileURL
        guard let data = try? Data(contentsOf: target), !data.isEmpty else {
            return StoreEnvelope()
        }
        if let decoded = try? JSONDecoder().decode(StoreEnvelope.self, from: data) {
            return decoded
        }
        return StoreEnvelope()
    }

    private func saveEnvelopeLocked(_ envelope: StoreEnvelope) {
        let target = fileURL
        let parent = target.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(envelope) else { return }
        do {
            try data.write(to: target, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
            _ = TrovePaths.markExcludedFromBackup(target)
        } catch {
            fputs("[NetworkVolumeBookmarkStore] save failed: \(error.localizedDescription)\n", stderr)
        }
    }
}
