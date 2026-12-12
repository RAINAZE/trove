import AppKit
import Foundation
import UniformTypeIdentifiers

extension AppState {
    // MARK: - Paths & Persistence

    var appSupportDir: URL { TrovePaths.appSupportDir() }
    var indexCacheDir: String { TrovePaths.indexCacheDir().path }
    var journalDir: String { TrovePaths.journalDir().path }
    var rememberedLibraryFile: URL { TrovePaths.appSupportDir().appendingPathComponent("library.txt") }
    var recentLibrariesFile: URL { TrovePaths.appSupportDir().appendingPathComponent("recent-libraries.json") }

    nonisolated static let maxUnpinnedRecentLibraries = 200

    private struct RegisteredInPlaceRoot {
        let path: String
        let libraryId: String
        let name: String?
        let updatedAtSeconds: Double
    }

    nonisolated static func normalizedLibraryPath(_ rawPath: String) -> String {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let std = URL(fileURLWithPath: trimmed).standardizedFileURL.path
        let stripped = (std.count > 1 && std.hasSuffix("/")) ? String(std.dropLast()) : std
        return stripped.precomposedStringWithCanonicalMapping
    }

    nonisolated static func canonicalLibraryPathKey(_ rawPath: String) -> String {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let res = URL(fileURLWithPath: trimmed).standardizedFileURL.resolvingSymlinksInPath().path
        let stripped = (res.count > 1 && res.hasSuffix("/")) ? String(res.dropLast()) : res
        return stripped.precomposedStringWithCanonicalMapping
    }

    nonisolated static func libraryPathsMatch(_ lhs: String, _ rhs: String) -> Bool {
        let lNorm = normalizedLibraryPath(lhs)
        let rNorm = normalizedLibraryPath(rhs)
        guard !lNorm.isEmpty, !rNorm.isEmpty else { return false }
        if lNorm == rNorm { return true }
        return canonicalLibraryPathKey(lhs) == canonicalLibraryPathKey(rhs)
    }

    private nonisolated static func capRecentLibraries(_ entries: [RecentLibraryEntry]) -> [RecentLibraryEntry] {
        var result: [RecentLibraryEntry] = []
        result.reserveCapacity(entries.count)
        var unpinnedCount = 0
        for entry in entries {
            if entry.pinned {
                result.append(entry)
            } else if unpinnedCount < maxUnpinnedRecentLibraries {
                result.append(entry)
                unpinnedCount += 1
            }
        }
        return result
    }

    private nonisolated static func loadRegisteredInPlaceRoots(stateRoot: URL) -> [RegisteredInPlaceRoot] {
        let regFile = stateRoot.appendingPathComponent("inplace_registry.json")
        guard let data = try? Data(contentsOf: regFile),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let roots = obj["roots"] as? [[String: Any]]
        else { return [] }

        let fm = FileManager.default
        let inplaceDir = stateRoot.appendingPathComponent("inplace", isDirectory: true)
        var out: [RegisteredInPlaceRoot] = []
        out.reserveCapacity(roots.count)

        for entry in roots {
            guard let libraryId = FFIJSON.nonEmptyStr(entry, "library_id", "libraryId") else {
                continue
            }
            let catPath = inplaceDir
                .appendingPathComponent(libraryId, isDirectory: true)
                .appendingPathComponent("catalog.sqlite")
                .path
            guard fm.fileExists(atPath: catPath) else { continue }

            guard let rawPath = FFIJSON.nonEmptyStr(entry, "abs_path", "absPath")
                ?? FFIJSON.nonEmptyStr(entry, "norm_path", "normPath")
            else { continue }

            let name = FFIJSON.trimmedStr(entry, "name")
            let tsMs = FFIJSON.int64(entry, "updated_at_ms", "updatedAtMs")
                ?? FFIJSON.int64(entry, "created_at_ms", "createdAtMs")
                ?? 0
            out.append(RegisteredInPlaceRoot(
                path: rawPath,
                libraryId: libraryId,
                name: name,
                updatedAtSeconds: tsMs > 0 ? Double(tsMs) / 1000.0 : 0
            ))
        }
        return out
    }

    private nonisolated static func fastDetectLibraryKindOnDisk(_ path: String, fm: FileManager) -> LibraryKind? {
        let url = URL(fileURLWithPath: path).standardizedFileURL
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else {
            return nil
        }
        let ext = url.pathExtension.lowercased()
        let manifestPath = url.appendingPathComponent("manifest.json").path
        let catalogPath = url.appendingPathComponent("catalog.sqlite").path
        let hasManifest = fm.fileExists(atPath: manifestPath) || SystemICloudDriveProvider.fastIsDataless(path: manifestPath)
        let hasCatalog = fm.fileExists(atPath: catalogPath) || SystemICloudDriveProvider.fastIsDataless(path: catalogPath)
        if (ext == "trovelib" && (hasManifest || hasCatalog)) || (hasManifest && hasCatalog) {
            return .troveManaged
        }
        var imagesIsDir: ObjCBool = false
        let metaPath = url.appendingPathComponent("metadata.json").path
        if fm.fileExists(atPath: url.appendingPathComponent("images").path, isDirectory: &imagesIsDir),
           imagesIsDir.boolValue,
           fm.fileExists(atPath: metaPath) || SystemICloudDriveProvider.fastIsDataless(path: metaPath)
        {
            return .eagleLegacy
        }
        return nil
    }

    func loadRecentLibraries() {
        let decoded: [RecentLibraryEntry]
        if let data = try? Data(contentsOf: recentLibrariesFile),
           let list = try? JSONDecoder().decode([RecentLibraryEntry].self, from: data)
        {
            decoded = list
        } else {
            decoded = []
        }

        let stateRoot = TrovePaths.stateRoot()
        let registeredInPlaceRoots = Self.loadRegisteredInPlaceRoots(stateRoot: stateRoot)
        var inPlaceByKey: [String: RegisteredInPlaceRoot] = [:]
        inPlaceByKey.reserveCapacity(registeredInPlaceRoots.count * 2)
        for root in registeredInPlaceRoots {
            let normKey = Self.normalizedLibraryPath(root.path)
            let canonKey = Self.canonicalLibraryPathKey(root.path)
            if !normKey.isEmpty { inPlaceByKey[normKey] = root }
            if !canonKey.isEmpty { inPlaceByKey[canonKey] = root }
        }

        let fm = FileManager.default
        var merged: [RecentLibraryEntry] = []
        merged.reserveCapacity(decoded.count + registeredInPlaceRoots.count)
        var indexByCanonKey: [String: Int] = [:]
        var indexByNormKey: [String: Int] = [:]

        for rawEntry in decoded {
            let trimmedPath = rawEntry.path.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedPath.isEmpty else { continue }
            let normKey = Self.normalizedLibraryPath(trimmedPath)
            let canonKey = Self.canonicalLibraryPathKey(trimmedPath)
            guard !canonKey.isEmpty else { continue }

            if let existingIdx = indexByCanonKey[canonKey] ?? indexByNormKey[normKey] {
                if !merged[existingIdx].pinned && rawEntry.pinned {
                    merged[existingIdx].isPinned = true
                }
                if merged[existingIdx].sourceProvider == nil, let sp = rawEntry.sourceProvider, !sp.isEmpty {
                    merged[existingIdx].sourceProvider = sp
                }
                if merged[existingIdx].libraryId == nil, let lid = rawEntry.libraryId, !lid.isEmpty {
                    merged[existingIdx].libraryId = lid
                }
                if merged[existingIdx].cloudProvider == nil, let cp = rawEntry.cloudProvider, !cp.isEmpty {
                    merged[existingIdx].cloudProvider = cp
                }
                continue
            }

            var updated = rawEntry
            if let matchedInPlace = inPlaceByKey[canonKey] ?? inPlaceByKey[normKey] {
                updated.kind = .inPlaceFolder
                if updated.libraryId == nil || updated.libraryId?.isEmpty == true {
                    updated.libraryId = matchedInPlace.libraryId
                }
            } else if let fastDetected = Self.fastDetectLibraryKindOnDisk(trimmedPath, fm: fm) {
                updated.kind = fastDetected
            } else if updated.kind == nil {
                // Keep offline/unmounted `.trovelib`/`.library`/`.inPlaceFolder` entries instead of evicting them.
                updated.kind = updated.resolvedKind
            }

            if updated.isApplePhotos {
                updated.kind = .inPlaceFolder
                if updated.sourceProvider == nil || updated.sourceProvider?.isEmpty == true {
                    updated.sourceProvider = ApplePhotosURI.sourceProviderKey
                }
                if updated.cloudProvider == nil || updated.cloudProvider?.isEmpty == true {
                    updated.cloudProvider = "iCloud Photos"
                }
            }

            let idx = merged.count
            indexByCanonKey[canonKey] = idx
            if !normKey.isEmpty { indexByNormKey[normKey] = idx }
            merged.append(updated)
        }

        // Merge untracked mounts from `STATE_DIR/inplace_registry.json` (read-only; never writes `inplace_registry.json`).
        for reg in registeredInPlaceRoots {
            let normKey = Self.normalizedLibraryPath(reg.path)
            let canonKey = Self.canonicalLibraryPathKey(reg.path)
            guard !canonKey.isEmpty else { continue }
            if indexByCanonKey[canonKey] != nil || indexByNormKey[normKey] != nil {
                continue
            }
            let isPhotos = RecentLibraryEntry.isApplePhotosMountPath(reg.path)
            let fallbackName: String = {
                if let n = reg.name, !n.isEmpty { return n }
                if isPhotos {
                    return TroveL10n.t("libmgr.badge.apple_photos", fallback: "Apple 照片")
                }
                let base = URL(fileURLWithPath: reg.path).lastPathComponent
                return base.isEmpty ? reg.path : base
            }()
            let entry = RecentLibraryEntry(
                path: reg.path,
                name: fallbackName,
                itemCount: 0,
                lastOpened: reg.updatedAtSeconds,
                kind: .inPlaceFolder,
                isPinned: nil,
                sourceProvider: isPhotos ? ApplePhotosURI.sourceProviderKey : nil,
                libraryId: reg.libraryId,
                cloudProvider: isPhotos ? "iCloud Photos" : nil
            )
            let idx = merged.count
            indexByCanonKey[canonKey] = idx
            if !normKey.isEmpty { indexByNormKey[normKey] = idx }
            merged.append(entry)
        }

        let capped = Self.capRecentLibraries(merged)
        if recentLibraries != capped {
            recentLibraries = capped
        }
    }

    private func persistRecentLibrariesImmediatelyIfAllowed() {
        recentLibrariesSaveWorkItem?.cancel()
        recentLibrariesSaveWorkItem = nil
        guard shouldPersistUserPreferences else { return }
        if let data = try? JSONEncoder().encode(recentLibraries) {
            try? data.write(to: recentLibrariesFile, options: .atomic)
        }
    }

    private func scheduleRecentLibrariesSaveIfAllowed() {
        guard shouldPersistUserPreferences else { return }
        recentLibrariesSaveWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.recentLibrariesSaveWorkItem = nil
            if self.shouldPersistUserPreferences,
               let data = try? JSONEncoder().encode(self.recentLibraries)
            {
                try? data.write(to: self.recentLibrariesFile, options: .atomic)
            }
        }
        recentLibrariesSaveWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    func flushRecentLibrariesSync() {
        guard let work = recentLibrariesSaveWorkItem else { return }
        work.cancel()
        recentLibrariesSaveWorkItem = nil
        if shouldPersistUserPreferences,
           let data = try? JSONEncoder().encode(recentLibraries)
        {
            try? data.write(to: recentLibrariesFile, options: .atomic)
        }
    }

    func recordRecentLibrary(
        path: String,
        name: String,
        count: Int,
        kind: LibraryKind,
        sourceProvider: String? = nil,
        libraryId: String? = nil,
        cloudProvider: String? = nil
    ) {
        let existing = recentLibraries.first(where: { Self.libraryPathsMatch($0.path, path) })
        var list = recentLibraries.filter { !Self.libraryPathsMatch($0.path, path) }

        let mergedSourceProvider: String? = {
            if let sp = sourceProvider?.trimmingCharacters(in: .whitespacesAndNewlines), !sp.isEmpty {
                return sp
            }
            if let existingSp = existing?.sourceProvider, !existingSp.isEmpty {
                return existingSp
            }
            if RecentLibraryEntry.isApplePhotosMountPath(path) {
                return ApplePhotosURI.sourceProviderKey
            }
            return nil
        }()
        let mergedLibraryId: String? = {
            if let lid = libraryId?.trimmingCharacters(in: .whitespacesAndNewlines), !lid.isEmpty {
                return lid
            }
            return existing?.libraryId
        }()
        let mergedCloudProvider: String? = {
            if let cp = cloudProvider?.trimmingCharacters(in: .whitespacesAndNewlines), !cp.isEmpty, cp != "Local" {
                return cp
            }
            if let existingCp = existing?.cloudProvider, !existingCp.isEmpty, existingCp != "Local" {
                return existingCp
            }
            if mergedSourceProvider == ApplePhotosURI.sourceProviderKey {
                return "iCloud Photos"
            }
            if self.cloudProvider.isUbiquitousPath(URL(fileURLWithPath: path)) {
                return "iCloud Drive"
            }
            return nil
        }()

        list.insert(
            RecentLibraryEntry(
                path: path,
                name: name,
                itemCount: count,
                lastOpened: Date().timeIntervalSince1970,
                kind: kind,
                isPinned: existing?.isPinned,
                sourceProvider: mergedSourceProvider,
                libraryId: mergedLibraryId,
                cloudProvider: mergedCloudProvider
            ),
            at: 0
        )

        let capped = Self.capRecentLibraries(list)
        if recentLibraries != capped {
            recentLibraries = capped
        }
        persistRecentLibrariesImmediatelyIfAllowed()
        WorkspaceWindowManager.shared.broadcastRecentLibraries(recentLibraries, excluding: self)
    }

    func togglePinLibrary(path: String) {
        if let idx = recentLibraries.firstIndex(where: { Self.libraryPathsMatch($0.path, path) }) {
            var next = recentLibraries
            next[idx].isPinned = !next[idx].pinned
            recentLibraries = Self.capRecentLibraries(next)
            persistRecentLibrariesImmediatelyIfAllowed()
            WorkspaceWindowManager.shared.broadcastRecentLibraries(recentLibraries, excluding: self)
            return
        }
        if !libraryPath.isEmpty && Self.libraryPathsMatch(libraryPath, path) {
            let activeCloud: String? = {
                if isApplePhotosLibrary { return "iCloud Photos" }
                if cloudProviderName != "Local" && !cloudProviderName.isEmpty { return cloudProviderName }
                return nil
            }()
            var next = recentLibraries
            next.insert(
                RecentLibraryEntry(
                    path: libraryPath,
                    name: libraryName,
                    itemCount: totalItems,
                    lastOpened: Date().timeIntervalSince1970,
                    kind: libraryKind,
                    isPinned: true,
                    sourceProvider: summary.sourceProvider,
                    libraryId: nil,
                    cloudProvider: activeCloud
                ),
                at: 0
            )
            recentLibraries = Self.capRecentLibraries(next)
            persistRecentLibrariesImmediatelyIfAllowed()
            WorkspaceWindowManager.shared.broadcastRecentLibraries(recentLibraries, excluding: self)
        }
    }

    /// Removes a library entry from the recent/known list.
    /// For In-Place libraries, also unregisters it from `STATE_DIR/inplace_registry.json` so it does
    /// not resurrect on next launch; optionally removes the derived `STATE_DIR/inplace/<library_id>/`
    /// index when `removeDerivedIndex == true`. NEVER touches or deletes user disk files.
    func removeRecentLibrary(
        path: String,
        unregisterInPlace: Bool = true,
        removeDerivedIndex: Bool = false
    ) {
        let matchedEntry = recentLibraries.first { Self.libraryPathsMatch($0.path, path) }
        let filtered = recentLibraries.filter { !Self.libraryPathsMatch($0.path, path) }
        let didRemoveFromRecents = (filtered.count != recentLibraries.count)
        if didRemoveFromRecents {
            recentLibraries = filtered
            persistRecentLibrariesImmediatelyIfAllowed()
            WorkspaceWindowManager.shared.broadcastRecentLibraries(recentLibraries, excluding: self)
        }
        if unregisterInPlace {
            Self.unregisterInPlaceLibraryFromRegistry(
                path: path,
                knownLibraryId: matchedEntry?.libraryId,
                removeDerivedIndex: removeDerivedIndex
            )
        }
    }

    private static func unregisterInPlaceLibraryFromRegistry(
        path: String,
        knownLibraryId: String?,
        removeDerivedIndex: Bool
    ) {
        let stateRoot = TrovePaths.stateRoot()
        let regFile = stateRoot.appendingPathComponent("inplace_registry.json")
        guard FileManager.default.fileExists(atPath: regFile.path),
              let data = try? Data(contentsOf: regFile),
              var jsonObj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let roots = jsonObj["roots"] as? [[String: Any]]
        else { return }

        let targetNorm = canonicalLibraryPathKey(path)
        var removedIds: [String] = []
        var keptRoots: [[String: Any]] = []
        keptRoots.reserveCapacity(roots.count)

        for entry in roots {
            let entryAbs = (entry["abs_path"] as? String) ?? (entry["absPath"] as? String) ?? ""
            let entryNorm = (entry["norm_path"] as? String) ?? (entry["normPath"] as? String) ?? ""
            let entryId = (entry["library_id"] as? String) ?? (entry["libraryId"] as? String) ?? ""
            let matchesPath = (!entryAbs.isEmpty && libraryPathsMatch(entryAbs, path))
                || (!entryNorm.isEmpty && (libraryPathsMatch(entryNorm, path) || canonicalLibraryPathKey(entryNorm) == targetNorm))
            let matchesId = (knownLibraryId?.isEmpty == false && entryId == knownLibraryId)
            if matchesPath || matchesId {
                if !entryId.isEmpty {
                    removedIds.append(entryId)
                }
            } else {
                keptRoots.append(entry)
            }
        }

        if keptRoots.count != roots.count {
            jsonObj["roots"] = keptRoots
            if let encoded = try? JSONSerialization.data(withJSONObject: jsonObj, options: [.prettyPrinted, .sortedKeys]) {
                try? encoded.write(to: regFile, options: .atomic)
            }
        }

        if removeDerivedIndex {
            let idsToClean = Set(removedIds + (knownLibraryId.map { [$0] } ?? [])).filter { !$0.isEmpty }
            let inplaceRoot = stateRoot.appendingPathComponent("inplace", isDirectory: true).standardizedFileURL
            let inplacePrefix = inplaceRoot.path + "/"
            for lid in idsToClean {
                let candidate = inplaceRoot.appendingPathComponent(lid, isDirectory: true).standardizedFileURL
                if candidate.path.hasPrefix(inplacePrefix),
                   FileManager.default.fileExists(atPath: candidate.path)
                {
                    try? FileManager.default.removeItem(at: candidate)
                }
            }
        }
    }

    /// Reads the configured `ignoreGlobs` for an In-Place library from `STATE_DIR/inplace_registry.json`.
    func currentInPlaceIgnoreGlobs(forPath targetPath: String? = nil) -> [String] {
        let pathToLookup = targetPath ?? libraryPath
        guard !pathToLookup.isEmpty else { return InPlaceMountOptions.defaultIgnoreGlobs }
        let regFile = TrovePaths.stateRoot().appendingPathComponent("inplace_registry.json")
        guard let data = try? Data(contentsOf: regFile),
              let jsonObj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let roots = jsonObj["roots"] as? [[String: Any]]
        else { return InPlaceMountOptions.defaultIgnoreGlobs }

        let targetNorm = Self.canonicalLibraryPathKey(pathToLookup)
        for entry in roots {
            let entryAbs = (entry["abs_path"] as? String) ?? (entry["absPath"] as? String) ?? ""
            let entryNorm = (entry["norm_path"] as? String) ?? (entry["normPath"] as? String) ?? ""
            let matches = (!entryAbs.isEmpty && Self.libraryPathsMatch(entryAbs, pathToLookup))
                || (!entryNorm.isEmpty && (Self.libraryPathsMatch(entryNorm, pathToLookup) || Self.canonicalLibraryPathKey(entryNorm) == targetNorm))
            if matches {
                if let arr = (entry["ignore_globs"] as? [String]) ?? (entry["ignoreGlobs"] as? [String]) {
                    return arr
                }
            }
        }
        return InPlaceMountOptions.defaultIgnoreGlobs
    }

    /// Updates `ignoreGlobs` for the currently open In-Place library (persisting to `catalog.sqlite`
    /// and `STATE_DIR/inplace_registry.json`) and triggers a clean full rescan.
    @discardableResult
    func updateInPlaceIgnoreGlobs(_ rawGlobs: [String]) async -> Bool {
        guard libraryKind == .inPlaceFolder, !isApplePhotosLibrary, !libraryPath.isEmpty else { return false }
        guard guardWritableForLibraryMutation() else { return false }
        var seen = Set<String>()
        let cleaned = rawGlobs
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
        let res = await mountInPlaceFolder(
            path: libraryPath,
            name: libraryName,
            ignoreGlobs: cleaned
        )
        switch res {
        case .success:
            showToast(
                TroveL10n.f("libio.s2.toast.ignore_rules_updated", fallback: "已更新原位忽略规则（%lld 条）并完成重新扫描", cleaned.count),
                severity: .success
            )
            return true
        case .failure(let err):
            showToast(
                TroveL10n.f("libio.s2.toast.ignore_rules_failed", fallback: "更新忽略规则失败：%@", err.localizedDescription),
                severity: .error
            )
            return false
        }
    }

    func applyLibraryProbeResult(_ probe: LibraryProbeResult) {
        guard let idx = recentLibraries.firstIndex(where: { Self.libraryPathsMatch($0.path, probe.path) }) else {
            return
        }
        var updated = recentLibraries[idx]

        if let probedKind = probe.kind {
            updated.kind = probedKind
            if let probedName = probe.name?.trimmingCharacters(in: .whitespacesAndNewlines),
               !probedName.isEmpty
            {
                updated.name = probedName
            }
        }
        if let probedCount = probe.itemCount, probedCount >= 0 {
            updated.itemCount = probedCount
        }
        if let probedSource = probe.sourceProvider?.trimmingCharacters(in: .whitespacesAndNewlines),
           !probedSource.isEmpty
        {
            updated.sourceProvider = probedSource
        } else if probe.isApplePhotos {
            updated.sourceProvider = ApplePhotosURI.sourceProviderKey
        }
        if let probedLibId = probe.libraryId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !probedLibId.isEmpty
        {
            updated.libraryId = probedLibId
        }
        if let probedCloud = probe.cloudProvider?.trimmingCharacters(in: .whitespacesAndNewlines),
           !probedCloud.isEmpty,
           probedCloud != "Local"
        {
            updated.cloudProvider = probedCloud
        } else if probe.isApplePhotos {
            if updated.cloudProvider == nil || updated.cloudProvider == "Local" {
                updated.cloudProvider = "iCloud Photos"
            }
        } else if probe.exists && !probe.isCloudSyncedPath
            && !self.cloudProvider.isUbiquitousPath(URL(fileURLWithPath: updated.path))
        {
            updated.cloudProvider = nil
        }

        guard updated != recentLibraries[idx] else { return }
        var next = recentLibraries
        next[idx] = updated
        recentLibraries = next
        scheduleRecentLibrariesSaveIfAllowed()
        WorkspaceWindowManager.shared.broadcastRecentLibraries(recentLibraries, excluding: self)
    }

    func resolveInitialLibraryPath(cliPath: String?) -> String? {
        if let cliPath, !cliPath.isEmpty, Self.detectLibraryKind(cliPath) != nil {
            return cliPath
        }
        if let envLib = ProcessInfo.processInfo.environment["EAGLE_REAL_LIB"],
           !envLib.isEmpty, Self.detectLibraryKind(envLib) != nil
        {
            return envLib
        }
        if let saved = try? String(contentsOf: rememberedLibraryFile, encoding: .utf8) {
            let trimmed = saved.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, Self.detectLibraryKind(trimmed) != nil {
                return trimmed
            }
        }
        return nil
    }

    nonisolated static func detectLibraryKind(_ path: String) -> LibraryKind? {
        detectLibraryKind(path, knownRecentKind: nil)
    }

    nonisolated static func detectLibraryKind(_ path: String, knownRecentKind: LibraryKind?) -> LibraryKind? {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let url = URL(fileURLWithPath: trimmed).standardizedFileURL
        let fm = FileManager.default
        let stateRoot = TrovePaths.stateRoot()

        // 1. Authoritative Rust probe (handles .trovelib, .library, and registered in_place roots,
        // including offline external volumes whose out-of-library catalog.sqlite still exists).
        if let probe = TroveLibraryHandle.probeLibrary(path: url.path, stateDir: stateRoot.path),
           let kind = probe.kind
        {
            if probe.exists || (kind == .inPlaceFolder && (probe.catalogPath?.isEmpty == false)) {
                return kind
            }
        }

        // 2. Direct `STATE_DIR/inplace_registry.json` check (supports offline volume recovery).
        if hasRegisteredInPlaceCatalog(for: url, stateRoot: stateRoot) {
            return .inPlaceFolder
        }

        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else {
            return nil
        }

        // 3. Direct on-disk structure fallback for `.trovelib` and Eagle `.library`.
        let hasManifest = fm.fileExists(atPath: url.appendingPathComponent("manifest.json").path)
        let hasCatalog = fm.fileExists(atPath: url.appendingPathComponent("catalog.sqlite").path)
        if (url.pathExtension.lowercased() == "trovelib" && (hasManifest || hasCatalog))
            || (hasManifest && hasCatalog)
        {
            return .troveManaged
        }

        var imagesIsDir: ObjCBool = false
        if fm.fileExists(atPath: url.appendingPathComponent("images").path, isDirectory: &imagesIsDir),
           imagesIsDir.boolValue,
           fm.fileExists(atPath: url.appendingPathComponent("metadata.json").path)
        {
            return .eagleLegacy
        }

        // 4. In-place directory recovery via known recent entry or persisted recent-libraries.json.
        if knownRecentKind == .inPlaceFolder {
            return .inPlaceFolder
        }
        if knownRecentKind == nil {
            let recentFile = stateRoot.appendingPathComponent("recent-libraries.json")
            if let data = try? Data(contentsOf: recentFile),
               let entries = try? JSONDecoder().decode([RecentLibraryEntry].self, from: data)
            {
                let targetStd = url.path
                let targetRes = url.resolvingSymlinksInPath().path
                if entries.contains(where: { rec in
                    guard rec.kind == .inPlaceFolder else { return false }
                    let rURL = URL(fileURLWithPath: rec.path).standardizedFileURL
                    return rURL.path == targetStd || rURL.resolvingSymlinksInPath().path == targetRes
                }) {
                    return .inPlaceFolder
                }
            }
        }

        return nil
    }

    nonisolated static func hasRegisteredInPlaceCatalog(for url: URL, stateRoot: URL) -> Bool {
        let regFile = stateRoot.appendingPathComponent("inplace_registry.json")
        guard let data = try? Data(contentsOf: regFile),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let roots = obj["roots"] as? [[String: Any]]
        else { return false }

        func cleanPath(_ p: String) -> String {
            let std = URL(fileURLWithPath: p).standardizedFileURL.path
            return (std.count > 1 && std.hasSuffix("/")) ? String(std.dropLast()) : std
        }
        let targetStd = cleanPath(url.path)
        let targetRes = cleanPath(url.resolvingSymlinksInPath().path)
        let fm = FileManager.default
        let inplaceDir = stateRoot.appendingPathComponent("inplace", isDirectory: true)

        for entry in roots {
            let absP = (entry["abs_path"] as? String) ?? (entry["absPath"] as? String) ?? ""
            let normP = (entry["norm_path"] as? String) ?? (entry["normPath"] as? String) ?? ""
            let match = (!absP.isEmpty && (cleanPath(absP) == targetStd || cleanPath(absP) == targetRes))
                || (!normP.isEmpty && (cleanPath(normP) == targetStd || cleanPath(normP) == targetRes))
            if match,
               let libId = (entry["library_id"] as? String) ?? (entry["libraryId"] as? String),
               !libId.isEmpty
            {
                let catPath = inplaceDir
                    .appendingPathComponent(libId, isDirectory: true)
                    .appendingPathComponent("catalog.sqlite")
                    .path
                if fm.fileExists(atPath: catPath) {
                    return true
                }
            }
        }
        return false
    }

    nonisolated static func looksLikeLibrary(_ path: String) -> Bool {
        detectLibraryKind(path) != nil
    }

    nonisolated static func inferLibraryKindFromPath(_ path: String) -> LibraryKind {
        if let detected = detectLibraryKind(path) {
            return detected
        }
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        if ext == "trovelib" { return .troveManaged }
        if ext == "library" { return .eagleLegacy }
        return .troveManaged
    }

    // MARK: - Create, Open, Checkpoint & Reload Library

    func openLibraryPanel() {
        let panel = NSOpenPanel()
        panel.treatsFilePackagesAsDirectories = false
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        var allowed: [UTType] = []
        if let troveType = UTType("com.trove.library")
            ?? UTType(filenameExtension: "trovelib", conformingTo: .package)
            ?? UTType(filenameExtension: "trovelib")
        {
            allowed.append(troveType)
        }
        if let eagleType = UTType("com.trove.eagle-library")
            ?? UTType(filenameExtension: "library", conformingTo: .package)
            ?? UTType(filenameExtension: "library")
        {
            allowed.append(eagleType)
        }
        allowed.append(.folder)
        panel.allowedContentTypes = allowed
        panel.message = TroveL10n.t("libio.s2.panel.open_library_msg", fallback: "选择 Trove (.trovelib)、Eagle (.library) 资源库或已挂载文件夹")
        panel.prompt = TroveL10n.t("libio.s2.panel.open_library_prompt", fallback: "打开资源库")
        if panel.runModal() == .OK, let url = panel.url {
            if Self.detectLibraryKind(url.path) != nil {
                openLibrary(path: url.path)
            } else {
                showToast(TroveL10n.t("libio.s2.toast.not_a_library", fallback: "所选目录不是 Trove 或 Eagle 资源库（可使用「新建资源库」或「挂载本地文件夹」）"))
            }
        }
    }

    @discardableResult
    func createManagedLibrary(
        at parentDir: URL,
        name: String,
        openAfter: Bool = true,
        initialImportURLs: [URL] = []
    ) async -> Result<String, LibraryOperationError> {
        let rawTrimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let stripped = rawTrimmed.lowercased().hasSuffix(".trovelib")
            ? String(rawTrimmed.dropLast(".trovelib".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            : rawTrimmed
        guard !stripped.isEmpty else {
            let err = LibraryOperationError.invalidName(TroveL10n.t("libio.s2.err.invalid_library_name", fallback: "请输入有效的资源库名称"))
            showToast(err.localizedDescription)
            return .failure(err)
        }
        if stripped.contains("/") || stripped.contains(":") || stripped == "." || stripped == ".." {
            let err = LibraryOperationError.invalidName(TroveL10n.t("libio.s2.err.invalid_library_name_chars", fallback: "资源库名称不能包含路径分隔符或冒号"))
            showToast(err.localizedDescription)
            return .failure(err)
        }

        let parentStd = parentDir.standardizedFileURL
        let canAutoCreateParent = cloudProvider.canAutoCreateCloudParentDirectory(parentStd)
        let targetURL = parentStd
            .appendingPathComponent("\(stripped).trovelib", isDirectory: true)
        if FileManager.default.fileExists(atPath: targetURL.path) {
            let err = LibraryOperationError.destinationAlreadyExists(targetURL.path)
            showToast(err.localizedDescription)
            return .failure(err)
        }

        let parentPrepError: String? = await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: parentStd.path, isDirectory: &isDir) {
                return isDir.boolValue ? nil : TroveL10n.t("libio.s2.err.parent_not_folder", fallback: "所选存放路径不是文件夹，请重新选择存放位置")
            }
            let grandParent = parentStd.deletingLastPathComponent()
            var grandIsDir: ObjCBool = false
            let grandExists = fm.fileExists(atPath: grandParent.path, isDirectory: &grandIsDir) && grandIsDir.boolValue
            guard canAutoCreateParent || grandExists else {
                return TroveL10n.t("libio.s2.err.parent_missing", fallback: "所选父目录不存在，请重新选择存放位置")
            }
            do {
                try fm.createDirectory(at: parentStd, withIntermediateDirectories: true)
                return nil
            } catch {
                return TroveL10n.f("libio.s2.err.create_parent_failed", fallback: "无法自动创建存放目录「%@」：%@", parentStd.lastPathComponent, error.localizedDescription)
            }
        }.value

        if let parentPrepError {
            let err = LibraryOperationError.creationFailed(parentPrepError)
            showToast(parentPrepError, severity: .warning)
            return .failure(err)
        }

        let targetPath = targetURL.path
        let res = await Task.detached(priority: .userInitiated) {
            TroveLibraryHandle.createManagedLibrary(path: targetPath, name: stripped)
        }.value

        let ok = (res?["status"] as? String) == "success"
        guard ok else {
            let msg = (res?["message"] as? String) ?? TroveL10n.t("libio.s2.err.create_library_failed", fallback: "创建资源库失败")
            let err = LibraryOperationError.creationFailed(msg)
            showToast(msg)
            return .failure(err)
        }

        let data = res?["data"] as? [String: Any]
        let createdPath = (data?["path"] as? String) ?? (res?["path"] as? String) ?? targetPath
        if let libKey = (data?["library_key"] as? String) ?? (data?["libraryId"] as? String) {
            TrovePaths.registerStableLibraryKey(libKey, for: URL(fileURLWithPath: createdPath))
        }

        if openAfter {
            let urlsToImport = initialImportURLs
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                openLibrary(path: createdPath) { [weak self] opened in
                    if opened, let self, !urlsToImport.isEmpty {
                        self.importExternalURLs(urlsToImport, targetFolderId: nil, preserveFolderStructure: true)
                    }
                    cont.resume()
                }
            }
        }
        return .success(createdPath)
    }

    /// Runs SQLite WAL checkpoint on the active library (no-op for Eagle legacy).
    /// Pass `synchronous: true` only during app termination (`applicationWillTerminate`).
    @discardableResult
    func checkpointCurrentLibrary(truncate: Bool = true, synchronous: Bool = false) -> Bool {
        guard let lib = libHandle else { return false }
        guard libraryKind != .eagleLegacy else { return false }
        if synchronous {
            var ok = false
            writeQueue.sync {
                ok = lib.checkpoint(truncate: truncate)
            }
            return ok
        } else {
            writeQueue.async {
                _ = lib.checkpoint(truncate: truncate)
            }
            return true
        }
    }

    func openLibrary(path: String, onOpened: (@MainActor (Bool) -> Void)? = nil) {
        let cacheDir = indexCacheDir
        let stateRootPath = TrovePaths.stateRoot().path
        let previousLib = libHandle
        let previousKind = libraryKind
        let previousPath = libraryPath
        let wasPreviousICloud = isICloudLibrary
        let wq = writeQueue
        let provider = cloudProvider
        let leaseMgr = cloudSoftLease
        openGeneration &+= 1
        let gen = openGeneration

        cloudStatusRefreshTask?.cancel()
        cloudStatusRefreshTask = nil
        cloudHydration.cancelAll(provider: provider)
        WorkspaceWindowManager.shared.unregisterCloudPresenter(for: self)

        let openTaskId = "lib.open.\(String(windowSessionId.uuidString.prefix(8)))"
        let openingDisplayName = URL(fileURLWithPath: path).lastPathComponent
        isLoadingLibrary = true
        TroveBackgroundScheduler.shared.registerTask(
            id: openTaskId,
            kind: .libraryOpen,
            title: TroveL10n.t("task.library_open", fallback: "正在打开与索引资源库"),
            detail: openingDisplayName,
            total: 0,
            canCancel: false
        )
        lightboxItemIdx = nil
        VideoWatchTracker.shared.flushAndEndSession(lib: previousLib, isReadOnly: !isWritable)
        privacyVault.lockVault(libraryKey: currentVaultLibraryKey)
        highlightReel.stop()
        videoShuffleSeed = nil
        watchSortOverride = nil
        contactPeekTarget = nil
        Task { await VideoContactPeekCache.shared.clearCache() }
        LightboxPreloadCache.shared.clear()
        AmbientAudioEngine.shared.stop()
        AudioHoverPreviewController.shared.stopImmediately()
        wallView?.releaseVideoFilmstripCache()
        wallView?.releaseFontLiveWallCache()
        lutLensState.releaseAll()
        clearSelection()

        Task.detached(priority: .userInitiated) {
            // Drain pending writes, WAL-checkpoint, and release soft cloud lease for previous library.
            if let previousLib, previousKind != .eagleLegacy {
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    wq.async {
                        _ = previousLib.checkpoint(truncate: true)
                        cont.resume()
                    }
                }
            }
            if !previousPath.isEmpty && previousKind == .troveManaged && wasPreviousICloud {
                leaseMgr.release(libraryURL: URL(fileURLWithPath: previousPath))
            }

            // Pre-open iCloud hydration gate: if `.trovelib`'s `manifest.json` or `catalog.sqlite`
            // is currently dataless (`SF_DATALESS` or `.icloud`), hydrate ONLY the catalog metadata
            // (never `media/*`) before handing the path to Rust SQLite.
            let targetURL = URL(fileURLWithPath: path).standardizedFileURL
            if targetURL.pathExtension.lowercased() == "trovelib" {
                let manifestURL = targetURL.appendingPathComponent("manifest.json")
                let catalogURL = targetURL.appendingPathComponent("catalog.sqlite")
                let needManifest = provider.isDataless(path: manifestURL.path)
                let needCatalog = provider.isDataless(path: catalogURL.path)
                if needManifest || needCatalog {
                    await MainActor.run { [weak self] in
                        guard let self, self.openGeneration == gen else { return }
                        self.isHydratingLibraryIndex = true
                        self.cloudSyncState = .hydratingIndex(0.1)
                        self.appendCloudSyncLog(
                            TroveL10n.t("libio.s2.log.hydrating_catalog", fallback: "检测到 iCloud 资源库核心索引处于云端占位态，正在按需下载索引…"),
                            category: "hydrate"
                        )
                    }
                    if needManifest {
                        try? provider.startDownloading(url: manifestURL)
                    }
                    if needCatalog {
                        try? provider.startDownloading(url: catalogURL)
                    }
                    let deadline = Date().addingTimeInterval(60.0)
                    var frac = 0.15
                    while Date() < deadline {
                        let mReady = !provider.isDataless(path: manifestURL.path)
                        let cReady = !provider.isDataless(path: catalogURL.path)
                        if mReady && cReady {
                            break
                        }
                        frac = min(0.92, frac + 0.08)
                        let curFrac = frac
                        await MainActor.run { [weak self] in
                            guard let self, self.openGeneration == gen else { return }
                            self.cloudSyncState = .hydratingIndex(curFrac)
                        }
                        try? await Task.sleep(nanoseconds: 250_000_000)
                    }
                    await MainActor.run { [weak self] in
                        guard let self, self.openGeneration == gen else { return }
                        self.isHydratingLibraryIndex = false
                    }
                }
            }

            let t0 = CFAbsoluteTimeGetCurrent()
            let detected = Self.detectLibraryKind(path)
            let handle: TroveLibraryHandle?
            var ffiErr: TroveLastError? = nil
            if detected == .inPlaceFolder {
                if let ip = TroveLibraryHandle.openInPlace(
                    rootDir: path,
                    stateDir: stateRootPath,
                    options: InPlaceMountOptions(fullScan: false)
                ) {
                    handle = ip
                } else {
                    let ipErr = TroveLibraryHandle.lastError()
                    let fallback = TroveLibraryHandle(path: path, cacheDir: cacheDir)
                    handle = fallback
                    if fallback == nil {
                        ffiErr = ipErr ?? TroveLibraryHandle.lastError()
                    }
                }
            } else {
                handle = TroveLibraryHandle(path: path, cacheDir: cacheDir)
                if handle == nil {
                    ffiErr = TroveLibraryHandle.lastError()
                }
            }
            if let handle {
                _ = handle.syncSetDeviceInfo(deviceId: leaseMgr.deviceId, hostName: leaseMgr.hostName)
            }
            let summary = handle?.summaryDict()
            if let summary {
                TrovePaths.registerAndMigrateLibraryKey(fromSummary: summary, for: URL(fileURLWithPath: path))
            }
            let ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
            let capturedErr = ffiErr

            await MainActor.run { [weak self] in
                guard let self, self.openGeneration == gen else {
                    onOpened?(false)
                    return
                }
                self.isLoadingLibrary = false
                self.isHydratingLibraryIndex = false
                TroveBackgroundScheduler.shared.finishTask(id: openTaskId)
                guard let handle else {
                    let baseName = URL(fileURLWithPath: path).lastPathComponent
                    if let detail = capturedErr?.displayText, !detail.isEmpty {
                        self.showToast(
                            TroveL10n.f("libio.s2.toast.open_failed_detail", fallback: "打开资源库失败（%@）：%@", baseName, detail),
                            severity: .error
                        )
                    } else {
                        self.showToast(
                            TroveL10n.f("libio.s2.toast.open_failed", fallback: "打开资源库失败：%@", baseName),
                            severity: .error
                        )
                    }
                    onOpened?(false)
                    return
                }
                self.completeOpenedLibrary(
                    handle: handle,
                    path: path,
                    summary: summary,
                    elapsedMs: ms,
                    isFreshInPlaceMount: false
                )
                onOpened?(true)
            }
        }
    }

    func completeOpenedLibrary(
        handle: TroveLibraryHandle,
        path: String,
        summary: [String: Any]?,
        elapsedMs: Double,
        isFreshInPlaceMount: Bool
    ) {
        self.libHandle = handle
        self.libraryPath = path
        self.canUndo = false
        self.canRedo = false
        self.undoLabel = ""
        self.redoLabel = ""
        self.scope = .all
        self.navHistory = [.all]
        self.navCursor = 0
        self.updateNavFlags()
        // Release previous library's session-activated fonts so external drives can eject cleanly,
        // and reset all Workspace Lens states/filters/references back to the fresh library scope.
        _ = FontActivationService.shared.unregisterAllOnTerminate()
        self.lensState.lutReferenceItemId = nil
        self.lensState.applyScopeChange(.all, fallbackLayoutMode: self.layoutMode)
        self.fontLensState.resetFilters()
        let savedVideoFiltersChanged = self.videoLensState.onFiltersChanged
        self.videoLensState.onFiltersChanged = nil
        self.videoLensState.resetFilters()
        self.videoLensState.onFiltersChanged = savedVideoFiltersChanged
        self.lutLensState.releaseAll()
        self.lutLensState.resetToBuiltInChart()
        self.lutLensState.intensity = 1.0
        self.clearPreservedLibrarySelection()
        self.inboxCount = 0
        self.filters.clear()
        self.searchText = ""
        self.searchMode = .keyword
        self.semanticNegativeQuery = ""
        self.semanticReferenceItemIdx = nil
        self.semanticScoreById.removeAll()
        self.semanticStatusMessage = nil
        self.semanticLatencyMs = 0
        self.preSimilaritySortField = nil
        self.preSimilaritySortDirection = nil
        self.activeWhitelistIds = nil
        self.activeSimilarityBanner = nil
        self.painterSourceItemIdx = nil
        self.compareItemIndices = nil
        self.surveyItemIndices = nil
        self.shelfItemIds = []
        self.showShelf = false
        self.customFolderColors = [:]
        self.itemRotationQuarters = [:]
        self.collapsedGroupKeys.removeAll()
        self.itemIdToIndexCache.removeAll()
        self.itemIdToIndexRev = UInt64.max
        self.lastSyncedViewMetaKey = nil
        self.folderPrivacy = [:]
        self.tagGroups = []
        self.activeBatchSheet = nil
        self.isInPlaceOfflineReadOnly = false
        self.isReconcilingInPlace = false
        self.syncSafeMode = false
        self.hasSyncConflict = false
        self.syncConflictFiles = []
        self.isCloudSyncedPath = false
        self.isICloudLibrary = false
        self.cloudProviderName = "Local"
        self.cloudSyncState = .local
        self.cloudStorageSummary = .empty
        self.cloudItemResidencyById = [:]
        self.cloudOnlyCount = 0
        self.cloudConflictVersions = []
        self.cloudSoftLeasePeer = nil
        self.isCloudSyncPaused = false
        self.cloudFilterMode = .all
        self.isHydratingLibraryIndex = false
        self.lastWriterHostName = nil
        self.lastWriterTimestampMs = nil
        self.xmpMode = .off
        self.pendingInPlaceDeleteItems = []
        self.pendingInPlaceDeleteOnConfirmed = nil
        self.inPlaceDeleteErrorMessage = nil
        self.isPerformingInPlaceSystemTrash = false
        self.renameItemAlsoRenameDiskFile = false
        self.cancelPendingInPlaceIngestDestination()

        let resolvedKind = LibraryKind.fromWireString(
            (summary?["libraryKind"] as? String) ?? (summary?["library_kind"] as? String)
        ) ?? (isFreshInPlaceMount ? .inPlaceFolder : Self.inferLibraryKindFromPath(path))
        self.libraryKind = resolvedKind

        let libURL = URL(fileURLWithPath: path)
        self.extendedMeta.load(for: libURL, libraryKind: resolvedKind, libHandle: handle)
        self.videoShuffleSeed = nil
        self.watchSortOverride = nil
        self.contactPeekTarget = nil
        self.highlightReel.stop()
        self.privacyVault.reloadVaultFolders(lib: handle, libraryKey: self.extendedMeta.currentLibraryKey)
        VideoWatchTracker.shared.reloadStats(lib: handle)
        if resolvedKind == .eagleLegacy && !self.extendedMeta.ocrCache.isEmpty {
            _ = handle.setOCRMap(self.extendedMeta.ocrCache)
        }
        self.vision.loadForLibrary(visionDir: self.extendedMeta.visionDirectoryURL)
        self.semanticEngine.loadForLibrary(libURL)
        self.faceEngine.loadForLibrary(libURL, appState: self)
        self.backgroundAIQueue.resetForLibraryChange()
        self.libraryOps.resetLibraryScopedState()
        self.duplicateController.resetForLibraryChange()
        SmartCullingEngine.shared.ensureLoaded(for: path)
        LocalVLMHub.shared.ensureLoaded(for: path)

        // Single-FSEvents invariant: explicitly disable `LibraryWatcher.swift` for `.inPlaceFolder`
        // (and `.troveManaged`); Rust `trove-ingest::watch` drives the sole FSEventStream for In-Place.
        self.libraryWatcher?.stop()
        self.libraryWatcher = nil
        if resolvedKind == .eagleLegacy {
            weak var weakSelf = self
            let watcher = LibraryWatcher(
                libraryURL: libURL,
                selfWriteTimestampMsProvider: { [weak handle] in
                    handle?.lastSelfWriteMs ?? 0
                }
            ) {
                DispatchQueue.main.async {
                    weakSelf?.reloadLibrary()
                }
            }
            watcher.start()
            self.libraryWatcher = watcher
        }

        if self.shouldPersistUserPreferences {
            try? (path + "\n").write(to: self.rememberedLibraryFile, atomically: true, encoding: .utf8)
        }

        if let summary {
            self.applySummaryDict(summary, fallbackPath: path, itemCount: handle.itemCount)
        } else {
            self.refreshSummary()
        }
        if self.shouldPersistUserPreferences {
            let resolvedCloudProvider: String? = {
                if self.isApplePhotosLibrary { return "iCloud Photos" }
                if self.cloudProvider.isUbiquitousPath(libURL) {
                    return (self.cloudProviderName == "Local" || self.cloudProviderName.isEmpty) ? "iCloud Drive" : self.cloudProviderName
                }
                if self.cloudProviderName != "Local" && !self.cloudProviderName.isEmpty {
                    return self.cloudProviderName
                }
                return nil
            }()
            let resolvedLibraryId = summary.flatMap { FFIJSON.nonEmptyStr($0, "libraryId", "library_id", "library_key") }
            self.recordRecentLibrary(
                path: path,
                name: self.libraryName,
                count: handle.itemCount,
                kind: self.libraryKind,
                sourceProvider: self.summary.sourceProvider,
                libraryId: resolvedLibraryId,
                cloudProvider: resolvedCloudProvider
            )
        }
        if self.shouldPersistUserPreferences {
            let libKey = TrovePaths.libraryKey(for: libURL)
            let restoredShelf = TrovePaths.loadShelfItemIds(forLibraryKey: libKey)
            if !restoredShelf.isEmpty {
                let existingShelf = restoredShelf.filter { self.itemIndex(forItemId: $0) != nil }
                if existingShelf.count != restoredShelf.count {
                    TrovePaths.saveShelfItemIds(existingShelf, forLibraryKey: libKey)
                }
                self.shelfItemIds = existingShelf.filter { !self.isItemHiddenInLockedVault(itemId: $0) }
            }
            self.customFolderColors = TrovePaths.loadFolderColors(forLibraryKey: libKey)
            self.itemRotationQuarters = TrovePaths.loadLightboxRotations(forLibraryKey: libKey)
        }
        self.ingestManager.bindLibrary(handle, libraryPath: path)
        WorkspaceWindowManager.shared.noteLibraryDidOpen(in: self)
        Task.detached(priority: .background) {
            TrovePaths.cleanupStaleClipboardStaging()
        }
        self.wallView?.resetForLibraryChange()
        self.listView?.resetForLibraryChange()
        self.mediaPipeline?.enableHDRDecode = (self.displayOptions.hdrDisplayMode != .sdrReference)
        self.mediaPipeline?.syncLightweightPreviews = (self.libraryKind == .troveManaged && self.cloudSyncPolicy.syncLightweightPreviews)
        self.mediaPipeline?.bindLibrary(handle, libPath: path, clearDiskCache: false)

        // iCloud Drive lifecycle wiring: detect ubiquity, acquire soft multi-device lease,
        // auto-enforce Sync-Safe when configured, and register shared NSFilePresenter.
        let ubiquitousPath = self.cloudProvider.isUbiquitousPath(libURL)
        self.isICloudLibrary = ubiquitousPath || (self.cloudProviderName.lowercased().contains("icloud"))
        if ubiquitousPath {
            self.isCloudSyncedPath = true
            if self.cloudProviderName == "Local" || self.cloudProviderName.isEmpty {
                self.cloudProviderName = "iCloud Drive"
            }
        }
        if self.isApplePhotosLibrary {
            self.applePhotosAuthState = ApplePhotosBridge.shared.currentAuthState(forceRefresh: true)
        }
        if self.libraryKind == .troveManaged && self.isICloudLibrary {
            if let peer = self.cloudSoftLease.acquireOnOpen(libraryURL: libURL) {
                self.cloudSoftLeasePeer = peer
                self.isWritable = false
                self.cloudSyncState = .leaseContended(peer)
                self.appendCloudSyncLog(
                    TroveL10n.f("libio.s2.log.peer_writing_ro", fallback: "检测到另一台设备「%@」正在写入，已自动进入只读保护", peer.hostName),
                    level: "warn",
                    category: "lease"
                )
            } else {
                self.cloudSoftLeasePeer = nil
                self.cloudSyncState = self.hasSyncConflict ? .conflicted(max(1, self.syncConflictFiles.count)) : .idleSynced
            }
            let devId = self.cloudSoftLease.deviceId
            let hostName = self.cloudSoftLease.hostName
            self.writeQueue.async {
                _ = handle.syncSetDeviceInfo(deviceId: devId, hostName: hostName)
            }
            WorkspaceWindowManager.shared.registerCloudPresenter(for: self, libraryURL: libURL)
            if self.cloudSyncPolicy.autoSyncSafeOnICloud && !self.syncSafeMode && self.isWritable && !self.hasSyncConflict {
                self.setSyncSafeMode(true)
            }
        } else if self.isApplePhotosLibrary {
            self.cloudSyncState = self.applePhotosAuthState.canReadLibrary
                ? .idleSynced
                : .offlineOrPaused(
                    TroveL10n.t("apple_photos.sync.auth_required", fallback: "需要「照片」访问权限")
                )
        } else if self.isICloudLibrary {
            self.cloudSyncState = self.hasSyncConflict ? .conflicted(max(1, self.syncConflictFiles.count)) : .idleSynced
        } else {
            WorkspaceWindowManager.shared.unregisterCloudPresenter(for: self)
            self.cloudSyncState = .local
        }
        self.refreshCloudStatus(silent: true)

        self.runQueryAndLayout()
        if !self.isSafeModeActive && (!self.isApplePhotosLibrary || self.applePhotosAuthState.canReadLibrary) {
            self.scheduleInitialL0Bake(lib: handle, layout: self.layoutHandle)
        }

        // For reopened In-Place libraries that are online, silently reconcile changes made while closed.
        if self.isApplePhotosLibrary {
            self.applePhotosSync.startObservingChanges { [weak self, weak handle] in
                guard let self, let handle, self.libHandle === handle, self.isApplePhotosLibrary, !self.isCloudSyncPaused else { return }
                Task { @MainActor [weak self] in
                    await self?.syncApplePhotosNow(silent: true, forceFull: false)
                }
            }
            if !self.isSafeModeActive && !isFreshInPlaceMount {
                if self.applePhotosAuthState.canReadLibrary {
                    Task { @MainActor [weak self, weak handle] in
                        guard let self, let handle, self.libHandle === handle else { return }
                        await self.syncApplePhotosNow(silent: true, forceFull: false)
                    }
                } else {
                    TroveDiagnostics.shared.log(
                        "[ApplePhotos] Photos access is not granted (state=\(self.applePhotosAuthState.rawValue)); thumbnails and sync paused until re-authorized.",
                        level: .warning,
                        category: .library
                    )
                    if self.shouldPersistUserPreferences && self.applePhotosAuthState == .notDetermined {
                        Task { @MainActor [weak self, weak handle] in
                            guard let self, let handle, self.libHandle === handle, self.isApplePhotosLibrary else { return }
                            await self.requestApplePhotosReauthorization()
                        }
                    }
                }
            }
        } else {
            self.applePhotosSync.stopObservingChanges()
            self.applePhotosAdjustedIds = []
            if !self.isSafeModeActive && resolvedKind == .inPlaceFolder && !isFreshInPlaceMount && !self.isInPlaceOfflineReadOnly {
                Task { @MainActor [weak self, weak handle] in
                    guard let self, let handle, self.libHandle === handle else { return }
                    _ = await self.reconcileInPlaceLibrary(changedPaths: [], fullScan: true, silent: true)
                }
            }
        }
        TroveDiagnostics.shared.log(
            "Opened library kind=\(resolvedKind.rawValue) items=\(handle.itemCount) writable=\(self.isWritable) conflict=\(self.hasSyncConflict) elapsedMs=\(String(format: "%.1f", elapsedMs))",
            level: .info,
            category: .library
        )

        let cacheDesc: String
        switch self.libraryKind {
        case .troveManaged:
            if self.hasSyncConflict {
                cacheDesc = TroveL10n.t("libio.s2.cache_desc.conflict_ro", fallback: "冲突只读保护")
            } else if self.syncSafeMode {
                cacheDesc = TroveL10n.t("libio.s2.cache_desc.sync_safe", fallback: "云同步安全")
            } else {
                cacheDesc = TroveL10n.t("libio.s2.cache_desc.native_sqlite", fallback: "原生 SQLite")
            }
        case .inPlaceFolder:
            if self.isApplePhotosLibrary {
                cacheDesc = TroveL10n.t("libio.s2.cache_desc.apple_photos", fallback: "Apple 照片原位索引")
            } else if self.hasSyncConflict {
                cacheDesc = TroveL10n.t("libio.s2.cache_desc.conflict_ro", fallback: "冲突只读保护")
            } else {
                cacheDesc = self.isInPlaceOfflineReadOnly
                    ? TroveL10n.t("libio.s2.cache_desc.inplace_offline_ro", fallback: "原位离线只读")
                    : TroveL10n.t("libio.s2.cache_desc.inplace_index", fallback: "原位索引")
            }
        case .eagleLegacy:
            cacheDesc = handle.cacheHit
                ? TroveL10n.t("libio.s2.cache_desc.cache_hit", fallback: "缓存命中")
                : TroveL10n.t("libio.s2.cache_desc.fresh_index", fallback: "新建索引")
        }
        self.showToast(
            TroveL10n.f("libio.s2.toast.loaded_items", fallback: "已加载 %lld 项 · %.1f ms（%@）", handle.itemCount, elapsedMs, cacheDesc)
        )
    }

    func reloadLibrary() {
        guard let lib = libHandle else { return }
        if libraryKind == .inPlaceFolder && !isInPlaceOfflineReadOnly {
            triggerInPlaceRescan()
            return
        }
        let pathSnap = libraryPath
        let reloadTaskId = "lib.open.\(String(windowSessionId.uuidString.prefix(8)))"
        isLoadingLibrary = true
        TroveBackgroundScheduler.shared.registerTask(
            id: reloadTaskId,
            kind: .libraryOpen,
            title: TroveL10n.t("task.library_reload", fallback: "刷新资源库索引"),
            detail: libraryName,
            total: 0,
            canCancel: false
        )
        Task.detached(priority: .userInitiated) {
            let ok = lib.reload()
            let sum = ok ? lib.summaryDict() : nil
            await MainActor.run { [weak self] in
                guard let self, self.libHandle === lib else { return }
                self.isLoadingLibrary = false
                TroveBackgroundScheduler.shared.finishTask(id: reloadTaskId)
                if ok {
                    if self.libraryKind == .eagleLegacy && !self.extendedMeta.ocrCache.isEmpty {
                        _ = lib.setOCRMap(self.extendedMeta.ocrCache)
                    } else if self.libraryKind != .eagleLegacy {
                        self.extendedMeta.reloadFromSQLite()
                    }
                    self.faceEngine.syncPeopleMapToLibrary(lib)
                    if let sum {
                        self.applySummaryDict(sum, fallbackPath: pathSnap, itemCount: lib.itemCount)
                    }
                    self.mediaPipeline?.rebindItemIndices(lib: lib)
                    self.runQueryAndLayout()
                    self.loadPrimaryInspector()
                    self.showToast(TroveL10n.t("libio.s2.toast.reloaded", fallback: "已刷新资源库索引"))
                } else {
                    self.showToast(TroveL10n.t("libio.s2.toast.reload_failed", fallback: "刷新索引失败"))
                }
            }
        }
    }

    func refreshSummary() {
        guard let lib = libHandle, let sum = lib.summaryDict() else { return }
        applySummaryDict(sum, fallbackPath: libraryPath, itemCount: lib.itemCount)
    }

    @discardableResult
    func guardWritableForLibraryMutation() -> Bool {
        guard isWritable else {
            if hasSyncConflict || !cloudConflictVersions.isEmpty {
                showToast(
                    readOnlyReasonMessage,
                    severity: .warning,
                    viewActionTitle: TroveL10n.t("libio.s2.action.resolve_sync_conflict", fallback: "处理同步冲突")
                ) { [weak self] in
                    self?.activeBatchSheet = .syncConflict
                }
            } else if cloudSoftLeasePeer != nil {
                showToast(
                    readOnlyReasonMessage,
                    severity: .warning,
                    viewActionTitle: TroveL10n.t("libio.s2.action.sync_settings", fallback: "同步设置")
                ) { [weak self] in
                    self?.openSettings(tab: .sync)
                }
            } else {
                showToast(readOnlyReasonMessage, severity: .warning)
            }
            return false
        }
        return true
    }

    /// Re-probes Rust `summary["writable"]` (and sync-conflict state) off the main thread.
    /// If a previously detected sync conflict has been cleared on disk, reloads the library
    /// handle so SQLite cleanly leaves read-only protection mode.
    func refreshWritableStatus(silent: Bool = false) {
        guard let lib = libHandle else { return }
        let wasWritable = isWritable
        let wasConflicted = hasSyncConflict
        let pathSnap = libraryPath
        let stateRootPath = TrovePaths.stateRoot().path
        let wq = writeQueue
        Task.detached(priority: .userInitiated) {
            let didReload: Bool
            if wasConflicted && !silent && !pathSnap.isEmpty {
                let probe = TroveLibraryHandle.probeLibrary(path: pathSnap, stateDir: stateRootPath)
                if probe?.hasSyncConflict == false {
                    didReload = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                        wq.async {
                            cont.resume(returning: lib.reload())
                        }
                    }
                } else {
                    didReload = false
                }
            } else {
                didReload = false
            }
            let sum = lib.summaryDict()
            await MainActor.run { [weak self] in
                guard let self, self.libHandle === lib else { return }
                guard let sum else {
                    if !silent {
                        self.showToast(TroveL10n.t("libio.s2.toast.writable_check_failed", fallback: "未能检测资源库写入状态"))
                    }
                    return
                }
                if didReload {
                    if self.libraryKind != .eagleLegacy {
                        self.extendedMeta.reloadFromSQLite()
                    }
                    self.applySummaryDict(sum, fallbackPath: pathSnap, itemCount: lib.itemCount)
                    self.mediaPipeline?.rebindItemIndices(lib: lib)
                    self.runQueryAndLayout()
                    self.loadPrimaryInspector()
                } else {
                    var next = self.summary
                    next.isInPlaceOfflineReadOnly = FFIJSON.bool(sum, "offlineReadOnly", "offline") ?? false
                    next.syncSafeMode = FFIJSON.bool(sum, "syncSafeMode", "sync_safe_mode") ?? next.syncSafeMode
                    next.hasSyncConflict = FFIJSON.bool(sum, "hasSyncConflict", "has_sync_conflict") ?? false
                    next.syncConflictFiles = FFIJSON.strArray(sum, "conflictFiles", "syncConflictFiles", "conflict_files") ?? []
                    next.isCloudSyncedPath = FFIJSON.bool(sum, "isCloudSyncedPath", "is_cloud_synced_path") ?? next.isCloudSyncedPath
                    if let rawXmp = FFIJSON.str(sum, "xmpMode", "xmp_mode") {
                        next.xmpMode = XmpSidecarMode.fromWireString(rawXmp)
                    }
                    let rawWritable = FFIJSON.bool(sum, "writable") ?? !next.isInPlaceOfflineReadOnly
                    next.isWritable = rawWritable
                        && !next.hasSyncConflict
                        && self.cloudConflictVersions.isEmpty
                        && self.cloudSoftLeasePeer == nil
                        && !self.isHydratingLibraryIndex
                    if self.summary != next {
                        self.summary = next
                    }
                }

                let nextWritable = self.isWritable
                if wasConflicted && !self.hasSyncConflict && nextWritable {
                    self.showToast(TroveL10n.t("libio.s2.toast.conflict_cleared_writable", fallback: "同步冲突已解除，已恢复可写模式"))
                } else if !wasWritable && nextWritable {
                    self.showToast(TroveL10n.t("libio.s2.toast.writable_restored", fallback: "已恢复可写模式，现在可以正常修改资源库"))
                } else if !silent {
                    if self.hasSyncConflict {
                        let cnt = max(1, self.syncConflictFiles.count)
                        self.showToast(
                            TroveL10n.f("libio.s2.toast.conflicts_remaining", fallback: "仍检测到 %lld 个云同步冲突副本，请先在 Finder 中处理后再重新检测", cnt)
                        )
                    } else if nextWritable {
                        self.showToast(TroveL10n.t("libio.s2.toast.currently_writable", fallback: "资源库当前可正常写入"))
                    } else {
                        self.showToast(self.readOnlyReasonMessage, severity: .warning)
                    }
                }
            }
        }
    }

    // MARK: - Sync-Safe Mode, Sync Conflict Recovery & XMP Sidecar (M4)

    func setSyncSafeMode(_ enabled: Bool) {
        guard libHandle != nil else { return }
        guard libraryKind != .eagleLegacy else {
            showToast(TroveL10n.t("libio.s2.toast.sync_safe_eagle_unsupported", fallback: "Eagle 兼容库不支持云同步安全模式（迁移为 .trovelib 后可用）"))
            return
        }
        guard guardWritableForLibraryMutation() else { return }
        if enabled == syncSafeMode { return }
        let pathSnap = libraryPath
        performSerializedWrite(
            operation: { handle, _ in
                handle.workflowMutate(
                    op: "library.set_sync_safe_mode",
                    payload: ["enabled": enabled]
                )
            },
            onComplete: { st, handle, ok, res, sum in
                if ok {
                    if let sum {
                        st.applySummaryDict(sum, fallbackPath: pathSnap, itemCount: handle.itemCount)
                    } else {
                        st.refreshSummary()
                    }
                    if st.syncSafeMode != enabled {
                        st.syncSafeMode = enabled
                    }
                    st.showToast(
                        enabled
                            ? TroveL10n.t("libio.s2.toast.sync_safe_enabled", fallback: "已开启云同步安全模式（SQLite 单文件 DELETE 日志）")
                            : TroveL10n.t("libio.s2.toast.sync_safe_disabled", fallback: "已关闭云同步安全模式（恢复 WAL 高性能日志）")
                    )
                } else {
                    st.refreshSummary()
                    st.showToast((res?["message"] as? String) ?? TroveL10n.t("libio.s2.toast.sync_safe_failed", fallback: "切换云同步安全模式失败"))
                }
            }
        )
    }

    func setXmpMode(_ mode: XmpSidecarMode) {
        guard libHandle != nil else { return }
        guard libraryKind == .inPlaceFolder else {
            showToast(TroveL10n.t("libio.s2.toast.xmp_inplace_only", fallback: "XMP Sidecar 互通仅适用于原位文件夹模式"))
            return
        }
        guard guardWritableForLibraryMutation() else { return }
        if mode == xmpMode { return }
        let pathSnap = libraryPath
        performSerializedWrite(
            operation: { handle, _ in
                handle.workflowMutate(
                    op: "library.set_xmp_mode",
                    payload: ["mode": mode.rawValue]
                )
            },
            onComplete: { st, handle, ok, res, sum in
                if ok {
                    if let sum {
                        st.applySummaryDict(sum, fallbackPath: pathSnap, itemCount: handle.itemCount)
                    } else {
                        st.refreshSummary()
                    }
                    if st.xmpMode != mode {
                        st.xmpMode = mode
                    }
                    switch mode {
                    case .off:
                        st.showToast(TroveL10n.t("libio.s2.toast.xmp_off", fallback: "已关闭 XMP Sidecar 互通"))
                    case .read:
                        st.showToast(
                            TroveL10n.t("libio.s2.toast.xmp_read_on", fallback: "已开启 XMP Sidecar「仅读取」模式，建议重新扫描以同步已有 .xmp 元数据"),
                            severity: .info,
                            viewActionTitle: TroveL10n.t("libio.s2.action.rescan_now", fallback: "立即重新扫描")
                        ) { [weak st] in
                            Task { @MainActor [weak st] in
                                _ = await st?.reconcileInPlaceLibrary(changedPaths: [], fullScan: true, silent: false)
                            }
                        }
                    case .readwrite:
                        st.showToast(
                            TroveL10n.t("libio.s2.toast.xmp_rw_on", fallback: "已开启 XMP Sidecar「读写同步」模式，建议重新扫描以同步已有 .xmp 元数据"),
                            severity: .info,
                            viewActionTitle: TroveL10n.t("libio.s2.action.rescan_now", fallback: "立即重新扫描")
                        ) { [weak st] in
                            Task { @MainActor [weak st] in
                                _ = await st?.reconcileInPlaceLibrary(changedPaths: [], fullScan: true, silent: false)
                            }
                        }
                    }
                } else {
                    st.refreshSummary()
                    st.showToast((res?["message"] as? String) ?? TroveL10n.t("libio.s2.toast.xmp_switch_failed", fallback: "切换 XMP 互通模式失败"))
                }
            }
        )
    }

    func revealSyncConflictFilesInFinder() {
        let fm = FileManager.default
        let libURL = libraryPath.isEmpty ? nil : URL(fileURLWithPath: libraryPath)
        let inPlaceCatalogDir: URL? = {
            guard libraryKind == .inPlaceFolder, let libURL else { return nil }
            return TrovePaths.stateRoot()
                .appendingPathComponent("inplace", isDirectory: true)
                .appendingPathComponent(TrovePaths.libraryKey(for: libURL), isDirectory: true)
        }()

        var urls: [URL] = []
        var seenPaths = Set<String>()
        for raw in syncConflictFiles {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            var candidates: [URL] = []
            if trimmed.hasPrefix("/") {
                candidates.append(URL(fileURLWithPath: trimmed))
            } else {
                if let libURL {
                    candidates.append(libURL.appendingPathComponent(trimmed))
                }
                if let inPlaceCatalogDir {
                    candidates.append(inPlaceCatalogDir.appendingPathComponent(trimmed))
                }
            }
            if let existing = candidates.first(where: { fm.fileExists(atPath: $0.path) }) {
                let std = existing.standardizedFileURL
                if seenPaths.insert(std.path).inserted {
                    urls.append(std)
                }
            }
        }

        if !urls.isEmpty {
            NSWorkspace.shared.activateFileViewerSelecting(urls)
        } else if let inPlaceCatalogDir, fm.fileExists(atPath: inPlaceCatalogDir.path) {
            NSWorkspace.shared.activateFileViewerSelecting([inPlaceCatalogDir])
        } else if let libURL, fm.fileExists(atPath: libURL.path) {
            NSWorkspace.shared.activateFileViewerSelecting([libURL])
        } else {
            showToast(TroveL10n.t("libio.s2.toast.conflict_location_not_found", fallback: "未找到同步冲突文件位置"))
        }
    }

    func applySummaryDict(_ sum: [String: Any], fallbackPath: String, itemCount: Int) {
        if let stableKey = FFIJSON.str(sum, "library_key"), !fallbackPath.isEmpty {
            TrovePaths.registerStableLibraryKey(stableKey, for: URL(fileURLWithPath: fallbackPath))
        }
        var next = summary
        if let rawKind = FFIJSON.str(sum, "libraryKind", "library_kind"),
           let parsedKind = LibraryKind.fromWireString(rawKind)
        {
            next.libraryKind = parsedKind
        } else if !fallbackPath.isEmpty {
            next.libraryKind = Self.inferLibraryKindFromPath(fallbackPath)
        }
        next.sourceProvider = FFIJSON.nonEmptyStr(sum, "sourceProvider", "source_provider")
        next.libraryName = FFIJSON.nonEmptyStr(sum, "name")
            ?? URL(fileURLWithPath: fallbackPath).deletingPathExtension().lastPathComponent
        next.totalItems = FFIJSON.int(sum, "itemCount") ?? itemCount
        next.aliveCount = FFIJSON.int(sum, "aliveCount") ?? 0
        next.aliveBytes = FFIJSON.uint64(sum, "aliveBytes") ?? 0
        next.unfiledCount = FFIJSON.int(sum, "unfiledCount") ?? 0
        next.untaggedCount = FFIJSON.int(sum, "untaggedCount") ?? 0
        next.missingCount = FFIJSON.int(sum, "missingCount", "missing_count") ?? 0
        next.deletedCount = FFIJSON.int(sum, "deletedCount") ?? 0
        next.isInPlaceOfflineReadOnly = FFIJSON.bool(sum, "offlineReadOnly", "offline") ?? false
        next.syncSafeMode = FFIJSON.bool(sum, "syncSafeMode", "sync_safe_mode") ?? false
        next.hasSyncConflict = FFIJSON.bool(sum, "hasSyncConflict", "has_sync_conflict") ?? false
        next.syncConflictFiles = FFIJSON.strArray(sum, "conflictFiles", "syncConflictFiles", "conflict_files") ?? []
        next.isCloudSyncedPath = FFIJSON.bool(sum, "isCloudSyncedPath", "is_cloud_synced_path") ?? false
        if next.sourceProvider == ApplePhotosURI.sourceProviderKey {
            next.cloudProviderName = "iCloud Photos"
            next.isICloudLibrary = true
        } else {
            if let rawCloudProv = FFIJSON.nonEmptyStr(sum, "cloudProvider", "cloud_provider") {
                next.cloudProviderName = rawCloudProv
            } else if !fallbackPath.isEmpty && cloudProvider.isUbiquitousPath(URL(fileURLWithPath: fallbackPath)) {
                next.cloudProviderName = "iCloud Drive"
            }
            next.isICloudLibrary = (!fallbackPath.isEmpty && cloudProvider.isUbiquitousPath(URL(fileURLWithPath: fallbackPath)))
                || next.cloudProviderName.lowercased().contains("icloud")
        }
        if let host = FFIJSON.nonEmptyStr(sum, "lastWriterHost", "last_writer_host") {
            next.lastWriterHostName = host
        }
        if let ts = FFIJSON.int64(sum, "lastWriterTsMs", "last_writer_ts_ms") {
            next.lastWriterTimestampMs = ts
        }
        next.xmpMode = XmpSidecarMode.fromWireString(FFIJSON.str(sum, "xmpMode", "xmp_mode"))
        let rawWritable = FFIJSON.bool(sum, "writable") ?? !next.isInPlaceOfflineReadOnly
        next.isWritable = rawWritable
            && !next.hasSyncConflict
            && cloudConflictVersions.isEmpty
            && cloudSoftLeasePeer == nil
            && !isHydratingLibraryIndex
        next.canUndo = FFIJSON.bool(sum, "canUndo", "can_undo") ?? false
        next.canRedo = FFIJSON.bool(sum, "canRedo", "can_redo") ?? false
        next.undoLabel = FFIJSON.str(sum, "undoLabel", "undo_label") ?? ""
        next.redoLabel = FFIJSON.str(sum, "redoLabel", "redo_label") ?? ""

        if let sc = sum["starCounts"] as? [Int], sc.count == 6 {
            next.starCounts = sc
        } else if let scNum = FFIJSON.numArray(sum, "starCounts"), scNum.count == 6 {
            next.starCounts = scNum.map(\.intValue)
        }

        next.folderTree = (FFIJSON.dictArray(sum, "folderTree") ?? []).compactMap(FolderTreeNode.init(dict:))
        next.flatFolders = (FFIJSON.dictArray(sum, "folders") ?? []).compactMap { f in
            guard let id = FFIJSON.str(f, "id"), let name = FFIJSON.str(f, "name") else { return nil }
            let rawSource = FFIJSON.trimmedStr(f, "source")?.lowercased()
            return FlatFolderItem(
                id: id,
                name: name,
                depth: FFIJSON.int(f, "depth") ?? 0,
                count: FFIJSON.int(f, "imageCount", "count") ?? 0,
                own: FFIJSON.int(f, "own") ?? 0,
                source: rawSource == "fs" ? "fs" : "virtual",
                fsRelDir: FFIJSON.str(f, "fsRelDir", "fs_rel_dir")
            )
        }
        next.folderPrivacy = TroveLibraryHandle.parseFolderPrivacyMap(from: sum)
        next.smartFolders = (FFIJSON.dictArray(sum, "smartFolders") ?? []).compactMap(SmartFolderItem.init(dict:))
        next.tags = (FFIJSON.dictArray(sum, "tags") ?? []).compactMap { t in
            guard let name = FFIJSON.str(t, "name") else { return nil }
            return SidebarTag(name: name, count: FFIJSON.int(t, "count") ?? 0)
        }
        next.tagGroups = (FFIJSON.dictArray(sum, "tagGroups", "tagsGroups", "tag_groups") ?? [])
            .compactMap(TagGroupItem.init(dict:))
        next.exts = (FFIJSON.dictArray(sum, "exts") ?? []).compactMap { e in
            guard let ext = FFIJSON.str(e, "ext") else { return nil }
            return SidebarExt(ext: ext, count: FFIJSON.int(e, "count") ?? 0)
        }
        if let extTable = TroveLibraryHandle.parseExtTable(from: sum) {
            AssetTaxonomy.hydrateExtTable(extTable)
        }
        next.formatCounts = (FFIJSON.dictArray(sum, "formatCounts") ?? []).compactMap { fc in
            guard let key = FFIJSON.str(fc, "key"), let label = FFIJSON.str(fc, "label") else { return nil }
            return FormatStat(key: key, label: label, count: FFIJSON.int(fc, "count") ?? 0)
        }
        let parsedDomains = TroveLibraryHandle.parseDomainCounts(from: sum)
        if !parsedDomains.isEmpty {
            next.domainCounts = parsedDomains
        } else if !next.exts.isEmpty {
            // Graceful fallback synthesis if a legacy summary lacks `domainCounts`.
            var buckets: [AssetDomain: Int] = [:]
            for e in next.exts where e.count > 0 {
                let d = AssetTaxonomy.domain(forExt: e.ext)
                if d != .unknown { buckets[d, default: 0] += e.count }
            }
            next.domainCounts = AssetDomain.userFacingDomains.map { DomainStat(domain: $0, count: buckets[$0] ?? 0) }
        } else {
            next.domainCounts = []
        }
        next.inboxCount = computeInboxCount(unfiledCount: next.unfiledCount)
        next.rebuildDerivedCaches()
        if summary != next {
            summary = next
        }
    }

    // MARK: - v0.9.0 Virtual & Compound Asset Write Actions

    private func performVirtualOrCompoundWrite(
        reloadInspector: Bool,
        successToast: String,
        failureFallbackToast: String,
        operation: @escaping (TroveLibraryHandle, String) -> [String: Any]?
    ) {
        let pathSnap = libraryPath
        performSerializedWrite(operation: operation) { state, lib, ok, res, sum in
            if ok {
                if let sum {
                    state.applySummaryDict(sum, fallbackPath: pathSnap, itemCount: lib.itemCount)
                }
                state.runQueryAndLayout()
                if reloadInspector {
                    state.loadPrimaryInspector()
                }
                state.showToast(successToast, severity: .success, undoable: true)
            } else {
                let errMsg = res.flatMap { FFIJSON.nonEmptyStr($0, "message") }
                    ?? TroveLibraryHandle.lastError()?.displayText
                state.showToast(errMsg ?? failureFallbackToast, severity: .error)
            }
        }
    }

    func createVirtualAsset(
        kind: VirtualPayloadKind,
        name: String,
        bodyText: String,
        bodyJson: [String: Any]? = nil,
        tags: [String] = [],
        url: String? = nil
    ) {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveName = trimmedName.isEmpty ? kind.displayName : trimmedName
        let activeFolders: [String]
        if case .folder(let fid) = scope {
            let isReadOnlyPhysicalInPlace = (libraryKind == .inPlaceFolder)
                && (flatFolders.first(where: { $0.id == fid })?.isPhysicalFS == true)
            activeFolders = isReadOnlyPhysicalInPlace ? [] : [fid]
        } else {
            activeFolders = []
        }
        performVirtualOrCompoundWrite(
            reloadInspector: false,
            successToast: TroveL10n.f("virtual.toast.created", fallback: "已创建「%@」", effectiveName),
            failureFallbackToast: TroveL10n.t("virtual.toast.create_failed", fallback: "创建轻量资产失败")
        ) { lib, jDir in
            lib.createVirtualAsset(
                kind: kind,
                name: effectiveName,
                bodyText: bodyText,
                bodyJson: bodyJson,
                tags: tags,
                folders: activeFolders,
                url: url,
                journalDir: jDir
            )
        }
    }

    func updateVirtualAsset(
        id: String,
        bodyText: String? = nil,
        bodyJson: [String: Any]? = nil,
        name: String? = nil
    ) {
        performVirtualOrCompoundWrite(
            reloadInspector: true,
            successToast: TroveL10n.t("virtual.toast.updated", fallback: "已更新内联资产"),
            failureFallbackToast: TroveL10n.t("virtual.toast.update_failed", fallback: "更新内联资产失败")
        ) { lib, jDir in
            lib.updateVirtualAsset(
                id: id,
                bodyText: bodyText,
                bodyJson: bodyJson,
                name: name,
                journalDir: jDir
            )
        }
    }

    func dissolveCompoundAsset(id: String) {
        performVirtualOrCompoundWrite(
            reloadInspector: true,
            successToast: TroveL10n.t("compound.toast.dissolved", fallback: "已拆散复合资产，成员已还原为独立文件"),
            failureFallbackToast: TroveL10n.t("compound.toast.dissolve_failed", fallback: "拆散复合资产失败")
        ) { lib, jDir in
            lib.dissolveCompound(id: id, journalDir: jDir)
        }
    }

    func setCompoundPrimaryMember(parentId: String, memberId: String) {
        performVirtualOrCompoundWrite(
            reloadInspector: true,
            successToast: TroveL10n.t("compound.toast.primary_updated", fallback: "已切换主成员文件"),
            failureFallbackToast: TroveL10n.t("compound.toast.primary_failed", fallback: "切换主成员失败")
        ) { lib, jDir in
            lib.setCompoundPrimary(parentId: parentId, memberId: memberId, journalDir: jDir)
        }
    }

    func scheduleInitialL0Bake(lib: TroveLibraryHandle, layout: TroveLayoutHandle?) {
        guard let store = mediaPipeline?.l0Store else { return }
        let libPathSnap = libraryPath
        let isManaged = (libraryKind == .troveManaged)
        Task.detached(priority: .utility) {
            let allIds = lib.allItemIds()
            let total = allIds.count
            guard total > 0 else { return }

            var candidates: [L0AstcAtlasStore.BakeCandidate] = []
            candidates.reserveCapacity(min(total, 50_000))
            var seen = [Bool](repeating: false, count: total)

            func appendCandidate(idx: UInt32, priority: Float) {
                let i = Int(idx)
                guard i >= 0 && i < total else { return }
                let iid = allIds[i]
                guard !iid.isEmpty else { return }
                let rawTp = lib.thumbPath(itemIdx: idx) ?? ""
                let rawOp = lib.originalPath(itemIdx: idx) ?? ""
                // Download-storm Gate 1: NEVER feed SF_DATALESS / .icloud evicted files into background ASTC bake.
                var safeTp = (!rawTp.isEmpty && !ICloudPlatformService.isDataless(path: rawTp)) ? rawTp : ""
                let safeOp = (!rawOp.isEmpty && !ICloudPlatformService.isDataless(path: rawOp)) ? rawOp : ""
                if safeTp.isEmpty && safeOp.isEmpty && isManaged {
                    if let previewPath = ICloudPlatformService.existingLightweightPreviewPath(libraryPath: libPathSnap, itemId: iid) {
                        safeTp = previewPath
                    }
                }
                guard !safeTp.isEmpty || !safeOp.isEmpty else { return }
                let mtime = lib.itemMediaInfo(itemIdx: idx)?.mtimeNs ?? 1
                candidates.append(L0AstcAtlasStore.BakeCandidate(
                    itemId: iid,
                    thumbPath: safeTp,
                    origPath: safeOp,
                    mtimeNs: mtime,
                    priority: priority
                ))
            }

            if let layout {
                if layout.isV4 {
                    layout.withRectsV4 { rects in
                        for (order, r) in rects.enumerated() where r.has_thumb != 0 {
                            let i = Int(r.item_idx)
                            guard i >= 0 && i < total, !seen[i] else { continue }
                            seen[i] = true
                            let prio: Float = order < 64 ? Float(order) * 0.01 : 2.0 + Float(order) * 0.001
                            appendCandidate(idx: r.item_idx, priority: prio)
                        }
                    }
                } else {
                    layout.withRects { rects in
                        for (order, r) in rects.enumerated() where r.has_thumb != 0 {
                            let i = Int(r.item_idx)
                            guard i >= 0 && i < total, !seen[i] else { continue }
                            seen[i] = true
                            let prio: Float = order < 64 ? Float(order) * 0.01 : 2.0 + Float(order) * 0.001
                            appendCandidate(idx: r.item_idx, priority: prio)
                        }
                    }
                }
            }
            for i in 0..<total where !seen[i] {
                appendCandidate(idx: UInt32(i), priority: 10.0 + Float(i) * 0.001)
            }
            if !candidates.isEmpty {
                store.scheduleStreamingBake(candidates: candidates)
            }
        }
    }

    // MARK: - Unified Serialized Write Queue (Zero Main-Thread Disk IO, Zero Concurrent Write Races)

    /// Core single-queue serialized write primitive shared by callback and async write wrappers.
    /// Brackets work on `writeQueue` with `LibraryWatcher.markSelfWrite()` and records iCloud soft-lease mutation.
    func enqueueOnWriteQueue<T>(
        lib: TroveLibraryHandle,
        operation: @escaping (TroveLibraryHandle, String) -> (result: T, didMutate: Bool),
        completion: @escaping (T, Bool, [String: Any]?) -> Void
    ) {
        let jdir = journalDir
        let pathSnap = libraryPath
        let watcher = libraryWatcher
        let isCloudManaged = (libraryKind == .troveManaged && isICloudLibrary && !pathSnap.isEmpty)
        let leaseMgr = cloudSoftLease
        watcher?.markSelfWrite()
        writeQueue.async {
            watcher?.markSelfWrite()
            let (res, didMutate) = operation(lib, jdir)
            if didMutate && isCloudManaged {
                leaseMgr.noteLocalMutation(libraryURL: URL(fileURLWithPath: pathSnap))
            }
            watcher?.markSelfWrite()
            let sum = didMutate ? lib.summaryDict() : nil
            completion(res, didMutate, sum)
        }
    }

    func executeOnWriteQueue<T>(
        lib: TroveLibraryHandle,
        operation: @escaping (TroveLibraryHandle, String) -> (result: T, didMutate: Bool)
    ) async -> (result: T, didMutate: Bool, summary: [String: Any]?) {
        await withCheckedContinuation { cont in
            enqueueOnWriteQueue(lib: lib, operation: operation) { res, didMutate, sum in
                cont.resume(returning: (res, didMutate, sum))
            }
        }
    }

    /// Executes a mutating Rust FFI operation on the single serial `writeQueue`, bracketed by
    /// `LibraryWatcher.markSelfWrite()` before and after completion, then applies UI refresh
    /// back on `@MainActor` only if the same library handle is still active.
    func performSerializedWrite(
        showBusySpinner: Bool = false,
        operation: @escaping (TroveLibraryHandle, String) -> [String: Any]?,
        onComplete: @escaping @MainActor (AppState, TroveLibraryHandle, Bool, [String: Any]?, [String: Any]?) -> Void
    ) {
        guard let lib = libHandle else { return }
        guard guardWritableForLibraryMutation() else { return }
        if showBusySpinner {
            isLoadingLibrary = true
        }
        enqueueOnWriteQueue(
            lib: lib,
            operation: { lib, jdir in
                let res = operation(lib, jdir)
                return (res, FFIJSON.isSuccess(res))
            },
            completion: { [weak self] res, ok, sum in
                DispatchQueue.main.async {
                    guard let self else { return }
                    if showBusySpinner {
                        self.isLoadingLibrary = false
                    }
                    guard self.libHandle === lib else { return }
                    onComplete(self, lib, ok, res, sum)
                    if !ok {
                        self.refreshWritableStatus(silent: true)
                    }
                }
            }
        )
    }

    func updateSelectedItems(spec: [String: Any]) {
        guard let lib = libHandle, !selectedItemIndices.isEmpty else { return }
        guard guardWritableForLibraryMutation() else { return }
        let ids = selectedItemIndices.compactMap { lib.itemId(itemIdx: $0) }
        guard !ids.isEmpty else { return }

        var normalizedSpec = spec
        if let addT = spec["addTags"] as? [String], !addT.isEmpty {
            normalizedSpec["addTags"] = addT.map { extendedMeta.canonicalTag($0) }.filter { !$0.isEmpty }
        }

        // Optimistic detail update for instant inspector/lightbox feedback
        if ids.count == 1, var det = inspector.selectedDetail {
            if let s = normalizedSpec["star"] as? Int { det["star"] = s }
            if let ann = normalizedSpec["annotation"] as? String { det["annotation"] = ann }
            if let u = normalizedSpec["url"] as? String { det["url"] = u }
            inspector.selectedDetail = det
        }

        let pathSnap = libraryPath
        let specCopy = normalizedSpec
        performSerializedWrite(
            operation: { handle, jdir in
                handle.updateItems(ids: ids, spec: specCopy, journalDir: jdir)
            },
            onComplete: { st, handle, ok, res, sum in
                if ok {
                    if let sum {
                        st.applySummaryDict(sum, fallbackPath: pathSnap, itemCount: handle.itemCount)
                    } else {
                        st.refreshSummary()
                    }
                    st.pendingScrollAnchor = st.wallView?.captureScrollAnchor()
                    st.runQueryAndLayout()
                    st.loadPrimaryInspector()
                    st.showToast(TroveL10n.f("libio.s2.toast.updated_items", fallback: "已更新 %lld 项", ids.count))
                } else {
                    st.loadPrimaryInspector()
                    st.showToast((res?["message"] as? String) ?? TroveL10n.t("libio.s2.toast.write_denied", fallback: "写入被拒绝"))
                }
            }
        )
    }

    func updateItems(ids: [String], spec: [String: Any], successToast: String? = nil) {
        guard libHandle != nil, !ids.isEmpty else { return }
        guard guardWritableForLibraryMutation() else { return }
        var normalizedSpec = spec
        if let addT = spec["addTags"] as? [String], !addT.isEmpty {
            normalizedSpec["addTags"] = addT.map { extendedMeta.canonicalTag($0) }.filter { !$0.isEmpty }
        }
        let pathSnap = libraryPath
        let specCopy = normalizedSpec
        performSerializedWrite(
            operation: { handle, jdir in
                handle.updateItems(ids: ids, spec: specCopy, journalDir: jdir)
            },
            onComplete: { st, handle, ok, res, sum in
                if ok {
                    if let sum {
                        st.applySummaryDict(sum, fallbackPath: pathSnap, itemCount: handle.itemCount)
                    } else {
                        st.refreshSummary()
                    }
                    st.pendingScrollAnchor = st.wallView?.captureScrollAnchor()
                    st.runQueryAndLayout()
                    st.loadPrimaryInspector()
                    if let successToast {
                        st.showToast(successToast)
                    }
                } else if let msg = res?["message"] as? String {
                    st.showToast(msg)
                }
            }
        )
    }

    func appendTags(_ tags: [String], toItemIds ids: [String]) {
        guard guardWritableForLibraryMutation() else { return }
        let canon = tags.map { extendedMeta.canonicalTag($0) }.filter { !$0.isEmpty }
        guard !canon.isEmpty, !ids.isEmpty else { return }
        updateItems(
            ids: ids,
            spec: ["addTags": canon],
            successToast: TroveL10n.f("libio.s2.toast.tags_added", fallback: "已添加标签 #%@", canon.joined(separator: ", #"))
        )
    }

    func addSelectedToFolder(folderId: String) {
        guard guardWritableForLibraryMutation() else { return }
        let ids = selectedItemIds()
        addItems(ids: ids, toFolder: folderId)
    }

    func removeSelectedFromFolder(folderId: String) {
        updateSelectedItems(spec: ["removeFolders": [folderId]])
    }

    func addItems(ids: [String], toFolder folderId: String) {
        guard libHandle != nil, !ids.isEmpty else { return }
        guard guardWritableForLibraryMutation() else { return }
        if libraryKind == .inPlaceFolder,
           flatFolders.first(where: { $0.id == folderId })?.isPhysicalFS == true
        {
            showToast(
                TroveL10n.t("libio.s2.toast.inplace_physical_readonly_move", fallback: "原位模式下磁盘物理目录为只读镜像，请归档至虚拟合集或在 Finder 中移动文件"),
                severity: .warning
            )
            return
        }
        var spec: [String: Any] = ["addFolders": [folderId]]
        let exclusiveRemovals = extendedMeta.siblingFolderIdsToRemove(whenAdding: folderId)
        if !exclusiveRemovals.isEmpty {
            spec["removeFolders"] = exclusiveRemovals
        }
        if let bp = extendedMeta.blueprint(for: folderId) {
            if !bp.autoTags.isEmpty {
                spec["addTags"] = bp.autoTags.map { extendedMeta.canonicalTag($0) }.filter { !$0.isEmpty }
            }
            if let s = bp.autoStar {
                spec["star"] = s
            }
            if let t = bp.autoTriage {
                extendedMeta.setTriage(t, for: ids)
                recomputeInboxCount()
            }
        }
        let toast = exclusiveRemovals.isEmpty
            ? TroveL10n.f("libio.s2.toast.filed_items", fallback: "已归档 %lld 项", ids.count)
            : TroveL10n.f("libio.s2.toast.filed_items_exclusive", fallback: "已归档 %lld 项（已触发互斥组切换）", ids.count)
        updateItems(ids: ids, spec: spec, successToast: toast)
    }

    func moveSelectedToTrash(onConfirmed: (@MainActor () -> Void)? = nil) {
        guard let lib = libHandle, !selectedItemIndices.isEmpty else { return }
        guard guardWritableForLibraryMutation() else { return }

        if libraryKind == .inPlaceFolder {
            let ordered = orderedSelectedIndices()
            let targets: [InPlaceDeleteItem] = ordered.compactMap { idx in
                guard let iid = lib.itemId(itemIdx: idx), !iid.isEmpty else { return nil }
                let name = lib.itemBrief(itemIdx: idx)?.name ?? iid
                let diskPath = lib.originalPath(itemIdx: idx)
                return InPlaceDeleteItem(id: iid, itemIdx: idx, name: name, diskPath: diskPath)
            }
            guard !targets.isEmpty else { return }
            inPlaceDeleteErrorMessage = nil
            pendingInPlaceDeleteOnConfirmed = onConfirmed
            pendingInPlaceDeleteItems = targets
            return
        }

        updateSelectedItems(spec: ["isDeleted": true])
        clearSelection()
        onConfirmed?()
    }

    func restoreSelectedFromTrash() {
        guard let lib = libHandle, !selectedItemIndices.isEmpty else { return }
        guard guardWritableForLibraryMutation() else { return }
        if libraryKind == .inPlaceFolder {
            let ids = selectedItemIndices.compactMap { lib.itemId(itemIdx: $0) }
            guard !ids.isEmpty else { return }
            clearSelection()
            let pathSnap = libraryPath
            performSerializedWrite(
                operation: { handle, jdir in
                    handle.runAction(
                        name: "trash.restore",
                        params: ["ids": ids],
                        dryRun: false,
                        journalDir: jdir
                    )
                },
                onComplete: { st, handle, ok, res, sum in
                    if ok {
                        if let sum {
                            st.applySummaryDict(sum, fallbackPath: pathSnap, itemCount: handle.itemCount)
                        } else {
                            st.refreshSummary()
                        }
                        st.pendingScrollAnchor = st.wallView?.captureScrollAnchor()
                        st.runQueryAndLayout()
                        st.loadPrimaryInspector()
                        st.showToast(TroveL10n.f("libio.s2.toast.restored_hidden", fallback: "已还原 %lld 项隐藏素材", ids.count))
                    } else {
                        st.showToast((res?["message"] as? String) ?? TroveL10n.t("libio.s2.toast.restore_failed", fallback: "还原失败"))
                    }
                }
            )
            return
        }
        updateSelectedItems(spec: ["isDeleted": false])
        clearSelection()
    }

    func promptRenamePrimaryItem() {
        guard guardWritableForLibraryMutation() else { return }
        guard let idx = primarySelectedIndex,
              let detail = inspector.selectedDetail ?? libHandle?.itemDetailDict(itemIdx: idx)
        else { return }
        renameTargetItemIdx = idx
        renameItemDraft = (detail["name"] as? String) ?? ""
        renameItemAlsoRenameDiskFile = false
    }

    func commitRenameItem(newName: String, renameDiskFile: Bool = false) {
        guard guardWritableForLibraryMutation() else {
            renameTargetItemIdx = nil
            renameItemAlsoRenameDiskFile = false
            return
        }
        guard let idx = renameTargetItemIdx else { return }
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        renameTargetItemIdx = nil
        renameItemAlsoRenameDiskFile = false
        renameItem(itemIdx: idx, newName: trimmed, renameDiskFile: renameDiskFile)
    }

    func renameItem(itemIdx: UInt32, newName: String, renameDiskFile: Bool = false) {
        guard guardWritableForLibraryMutation() else { return }
        guard let lib = libHandle,
              let iid = lib.itemId(itemIdx: itemIdx) else { return }
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let isInPlace = (libraryKind == .inPlaceFolder)
        let effectiveRenameDisk = isInPlace ? renameDiskFile : false
        var params: [String: Any] = ["iid": iid, "new_name": trimmed]
        if isInPlace {
            params["rename_disk"] = effectiveRenameDisk
        }
        let paramsCopy = params
        let pathSnap = libraryPath
        performSerializedWrite(
            operation: { handle, jdir in
                handle.runAction(
                    name: "rename.item",
                    params: paramsCopy,
                    dryRun: false,
                    journalDir: jdir
                )
            },
            onComplete: { st, handle, ok, res, sum in
                if ok {
                    st.mediaPipeline?.invalidateItem(itemId: iid)
                    if let sum {
                        st.applySummaryDict(sum, fallbackPath: pathSnap, itemCount: handle.itemCount)
                    } else {
                        st.refreshSummary()
                    }
                    st.runQueryAndLayout()
                    st.loadPrimaryInspector()
                    if isInPlace {
                        st.showToast(
                            effectiveRenameDisk
                                ? TroveL10n.f("libio.s2.toast.renamed_item_and_disk", fallback: "已重命名条目及磁盘文件为「%@」", trimmed)
                                : TroveL10n.f("libio.s2.toast.renamed_alias_only", fallback: "已重命名显示标题为「%@」（原磁盘文件名未变动）", trimmed)
                        )
                    } else {
                        st.showToast(TroveL10n.f("libio.s2.toast.renamed_item", fallback: "已重命名为「%@」", trimmed))
                    }
                } else {
                    st.showToast((res?["message"] as? String) ?? TroveL10n.t("libio.s2.toast.rename_failed", fallback: "重命名失败"))
                }
            }
        )
    }

    func commitCreateFolder() {
        guard libHandle != nil else { return }
        guard guardWritableForLibraryMutation() else {
            showNewFolderSheet = false
            return
        }
        let name = newFolderNameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        var params: [String: Any] = ["name": name]
        if let pid = newFolderParentId, !pid.isEmpty {
            params["parent_id"] = pid
        }
        showNewFolderSheet = false
        newFolderNameDraft = ""
        newFolderParentId = nil
        let pathSnap = libraryPath
        let paramsCopy = params
        performSerializedWrite(
            operation: { handle, jdir in
                handle.runAction(name: "folder.create", params: paramsCopy, dryRun: false, journalDir: jdir)
            },
            onComplete: { st, handle, ok, res, sum in
                if ok {
                    if let sum {
                        st.applySummaryDict(sum, fallbackPath: pathSnap, itemCount: handle.itemCount)
                    } else {
                        st.refreshSummary()
                    }
                    st.showToast(TroveL10n.f("libio.s2.toast.folder_created", fallback: "已新建文件夹「%@」", name))
                } else {
                    st.showToast((res?["message"] as? String) ?? TroveL10n.t("libio.s2.toast.folder_create_failed", fallback: "新建文件夹失败"))
                }
            }
        )
    }

    func commitRenameFolder() {
        guard libHandle != nil, let fid = renameFolderId else { return }
        guard guardWritableForLibraryMutation() else {
            renameFolderId = nil
            return
        }
        if libraryKind == .inPlaceFolder,
           flatFolders.first(where: { $0.id == fid })?.isPhysicalFS == true
        {
            renameFolderId = nil
            showToast(TroveL10n.t("libio.s2.toast.inplace_physical_readonly_rename", fallback: "原位模式下磁盘物理目录为只读镜像，请在 Finder 中重命名"))
            return
        }
        let name = renameFolderDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        renameFolderId = nil
        let pathSnap = libraryPath
        performSerializedWrite(
            operation: { handle, jdir in
                handle.runAction(name: "folder.rename", params: ["fid": fid, "name": name], dryRun: false, journalDir: jdir)
            },
            onComplete: { st, handle, ok, res, sum in
                if ok {
                    if let sum {
                        st.applySummaryDict(sum, fallbackPath: pathSnap, itemCount: handle.itemCount)
                    } else {
                        st.refreshSummary()
                    }
                    st.showToast(TroveL10n.f("libio.s2.toast.folder_renamed", fallback: "文件夹已重命名为「%@」", name))
                } else {
                    st.showToast((res?["message"] as? String) ?? TroveL10n.t("libio.s2.toast.rename_failed", fallback: "重命名失败"))
                }
            }
        )
    }

    func deleteFolder(id: String) {
        guard libHandle != nil else { return }
        guard guardWritableForLibraryMutation() else { return }
        if libraryKind == .inPlaceFolder,
           flatFolders.first(where: { $0.id == id })?.isPhysicalFS == true
        {
            showToast(TroveL10n.t("libio.s2.toast.inplace_physical_readonly_delete", fallback: "原位模式下禁止从 Trove 删除磁盘物理目录，请在 Finder 中操作"))
            return
        }
        var deletedSubtreeIds: Set<String> = [id]
        func collectSubtree(_ nodes: [FolderTreeNode], insideTarget: Bool) {
            for node in nodes {
                let inSubtree = insideTarget || node.id == id
                if inSubtree {
                    deletedSubtreeIds.insert(node.id)
                }
                if !node.children.isEmpty {
                    collectSubtree(node.children, insideTarget: inSubtree)
                }
            }
        }
        collectSubtree(folderTree, insideTarget: false)
        let deletedIdsSnap = deletedSubtreeIds

        let pathSnap = libraryPath
        performSerializedWrite(
            operation: { handle, jdir in
                handle.runAction(name: "folder.delete", params: ["fid": id, "recursive": true], dryRun: false, journalDir: jdir)
            },
            onComplete: { st, handle, ok, res, sum in
                if ok {
                    if case .folder(let cur) = st.scope, deletedIdsSnap.contains(cur) {
                        st.setScope(.all)
                    }
                    if let sum {
                        st.applySummaryDict(sum, fallbackPath: pathSnap, itemCount: handle.itemCount)
                    } else {
                        st.refreshSummary()
                    }
                    st.runQueryAndLayout()
                    st.showToast(TroveL10n.t("libio.s2.toast.folder_deleted", fallback: "已删除文件夹（可用 ⌘Z 撤销）"))
                } else {
                    st.showToast((res?["message"] as? String) ?? TroveL10n.t("libio.s2.toast.folder_delete_failed", fallback: "删除文件夹失败"))
                }
            }
        )
    }

    func importFilesPanel() {
        guard libHandle != nil else { return }
        guard guardWritableForLibraryMutation() else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.treatsFilePackagesAsDirectories = false
        panel.message = TroveL10n.t("libio.s2.panel.import_msg", fallback: "选择要导入当前资源库的文件或文件夹")
        panel.prompt = TroveL10n.t("libio.s2.panel.import_prompt", fallback: "导入")

        let accessory = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 34))
        let preserveCheckbox = NSButton(
            checkboxWithTitle: TroveL10n.t("libio.s2.panel.preserve_hierarchy", fallback: "保留文件夹层级结构"),
            target: nil,
            action: nil
        )
        preserveCheckbox.state = .on
        preserveCheckbox.translatesAutoresizingMaskIntoConstraints = false
        accessory.addSubview(preserveCheckbox)
        NSLayoutConstraint.activate([
            preserveCheckbox.leadingAnchor.constraint(equalTo: accessory.leadingAnchor, constant: 12),
            preserveCheckbox.centerYAnchor.constraint(equalTo: accessory.centerYAnchor),
            preserveCheckbox.trailingAnchor.constraint(lessThanOrEqualTo: accessory.trailingAnchor, constant: -12),
        ])
        panel.accessoryView = accessory

        if panel.runModal() == .OK, !panel.urls.isEmpty {
            let preserveHierarchy = (preserveCheckbox.state == .on)
            importExternalURLs(panel.urls, targetFolderId: nil, preserveFolderStructure: preserveHierarchy)
        }
    }

    func importExternalURLs(
        _ urls: [URL],
        targetFolderId: String? = nil,
        preserveFolderStructure: Bool = true
    ) {
        guard libHandle != nil else { return }
        guard guardWritableForLibraryMutation() else { return }
        guard !urls.isEmpty else { return }
        if libraryKind == .inPlaceFolder {
            Task { @MainActor [weak self] in
                guard let self else { return }
                _ = await self.importExternalURLsIntoInPlace(
                    urls,
                    targetFolderId: targetFolderId,
                    preserveFolderStructure: preserveFolderStructure,
                    reason: TroveL10n.t("libio.s2.reason.import_assets", fallback: "导入素材"),
                    showToastOnComplete: true
                )
            }
            return
        }
        importController.startImport(
            urls,
            appState: self,
            targetFolderId: targetFolderId,
            preserveFolderStructure: preserveFolderStructure
        )
    }

    /// Refreshes library summary, query, and layout after a streaming or clipboard import
    /// while preserving scroll position and existing selection when possible.
    func applyPostImportRefresh(lib: TroveLibraryHandle, importedIds: [String]) async {
        guard libHandle === lib else { return }
        let pathSnap = libraryPath
        let savedSelectedIds = selectedItemIds()
        let savedPrimaryId = primarySelectedIndex.flatMap { lib.itemId(itemIdx: $0) }
        let savedAnchor = wallView?.captureScrollAnchor()

        let sum = await Task.detached(priority: .userInitiated) {
            lib.summaryDict()
        }.value

        guard libHandle === lib else { return }
        mediaPipeline?.rebindItemIndices(lib: lib)
        if let sum {
            applySummaryDict(sum, fallbackPath: pathSnap, itemCount: lib.itemCount)
        } else {
            refreshSummary()
        }
        pendingScrollAnchor = savedAnchor
        runQueryAndLayout()

        if !savedSelectedIds.isEmpty {
            var restored = Set<UInt32>()
            restored.reserveCapacity(savedSelectedIds.count)
            for iid in savedSelectedIds {
                if let idx = itemIndex(forItemId: iid) {
                    restored.insert(idx)
                }
            }
            let restoredPrimary = savedPrimaryId.flatMap { itemIndex(forItemId: $0) }
            if !restored.isEmpty {
                setSelection(restored, primary: restoredPrimary)
                listView?.syncState()
            }
        }

        if !importedIds.isEmpty {
            scheduleL0BakeForItems(lib: lib, itemIds: importedIds)
            if !isSafeModeActive {
                TroveBackgroundScheduler.shared.enqueuePostIngestWork(
                    appState: self,
                    itemIds: importedIds,
                    queue: backgroundAIQueue,
                    reason: "import"
                )
            }
        }
    }

    /// 250ms-coalesced incremental refresh invoked by `IngestManager` when browser extension
    /// or Watch Folder adds assets in the background, without interrupting active user selection.
    func applyIncrementalIngestRefresh(
        lib: TroveLibraryHandle,
        importedCount: Int,
        source: String,
        importedIds: [String] = []
    ) async {
        guard libHandle === lib else { return }
        let pathSnap = libraryPath
        let savedSelectedIds = selectedItemIds()
        let savedPrimaryId = primarySelectedIndex.flatMap { lib.itemId(itemIdx: $0) }
        let savedAnchor = wallView?.captureScrollAnchor()

        let sum = await Task.detached(priority: .userInitiated) {
            lib.summaryDict()
        }.value

        guard libHandle === lib else { return }
        mediaPipeline?.rebindItemIndices(lib: lib)
        if let sum {
            applySummaryDict(sum, fallbackPath: pathSnap, itemCount: lib.itemCount)
        } else {
            refreshSummary()
        }
        pendingScrollAnchor = savedAnchor
        runQueryAndLayout()

        if !savedSelectedIds.isEmpty {
            var restored = Set<UInt32>()
            restored.reserveCapacity(savedSelectedIds.count)
            for iid in savedSelectedIds {
                if let idx = itemIndex(forItemId: iid) {
                    restored.insert(idx)
                }
            }
            let restoredPrimary = savedPrimaryId.flatMap { itemIndex(forItemId: $0) }
            if restored != selectedItemIndices || restoredPrimary != primarySelectedIndex {
                setSelection(restored, primary: restoredPrimary)
                listView?.syncState()
            }
        }

        if importedCount > 0 || !importedIds.isEmpty {
            var seen = Set<String>()
            var combinedIds: [String] = []
            for iid in importedIds where !iid.isEmpty && seen.insert(iid).inserted {
                combinedIds.append(iid)
            }
            if importedCount > 0 {
                let recentIds = ingestManager.recentIngests
                    .prefix(min(max(importedCount, 1), 32))
                    .compactMap(\.itemId)
                for iid in recentIds where !iid.isEmpty && seen.insert(iid).inserted {
                    combinedIds.append(iid)
                }
            }
            if !combinedIds.isEmpty {
                scheduleL0BakeForItems(lib: lib, itemIds: combinedIds)
                if !isSafeModeActive {
                    let trigger: AutoRuleTriggerKind = source.lowercased().contains("watch") ? .watch : .ingest
                    applyEnabledAutoRules(trigger: trigger, itemIds: combinedIds)
                }
            }
            if !isSafeModeActive {
                TroveBackgroundScheduler.shared.enqueuePostIngestWork(
                    appState: self,
                    itemIds: combinedIds,
                    queue: backgroundAIQueue,
                    reason: source
                )
            }
        }
    }

    func scheduleL0BakeForItems(lib: TroveLibraryHandle, itemIds: [String]) {
        guard let store = mediaPipeline?.l0Store, !itemIds.isEmpty else { return }
        let idSet = Set(itemIds)
        let libPathSnap = libraryPath
        let isManaged = (libraryKind == .troveManaged)
        Task.detached(priority: .utility) {
            let allIds = lib.allItemIds()
            var candidates: [L0AstcAtlasStore.BakeCandidate] = []
            candidates.reserveCapacity(min(idSet.count, allIds.count))
            for (i, iid) in allIds.enumerated() where idSet.contains(iid) {
                let idx = UInt32(i)
                let rawTp = lib.thumbPath(itemIdx: idx) ?? ""
                let rawOp = lib.originalPath(itemIdx: idx) ?? ""
                var safeTp = (!rawTp.isEmpty && !ICloudPlatformService.isDataless(path: rawTp)) ? rawTp : ""
                let safeOp = (!rawOp.isEmpty && !ICloudPlatformService.isDataless(path: rawOp)) ? rawOp : ""
                if safeTp.isEmpty && safeOp.isEmpty && isManaged {
                    if let previewPath = ICloudPlatformService.existingLightweightPreviewPath(libraryPath: libPathSnap, itemId: iid) {
                        safeTp = previewPath
                    }
                }
                guard !safeTp.isEmpty || !safeOp.isEmpty else { continue }
                let mtime = lib.itemMediaInfo(itemIdx: idx)?.mtimeNs ?? 1
                candidates.append(L0AstcAtlasStore.BakeCandidate(
                    itemId: iid,
                    thumbPath: safeTp,
                    origPath: safeOp,
                    mtimeNs: mtime,
                    priority: 0.05
                ))
            }
            if !candidates.isEmpty {
                store.scheduleStreamingBake(candidates: candidates)
            }
        }
    }

    private static func extractHistoryActionLabel(from res: [String: Any]?) -> String? {
        guard let res else { return nil }
        if let data = res["data"] as? [String: Any],
           let lbl = data["label"] as? String, !lbl.isEmpty
        {
            return lbl
        }
        if let lbl = res["label"] as? String, !lbl.isEmpty {
            return lbl
        }
        return nil
    }

    private static func didPerformHistoryStep(_ res: [String: Any]?) -> Bool {
        guard let res else { return false }
        if let data = res["data"] as? [String: Any],
           let performed = data["performed"] as? Bool
        {
            return performed
        }
        if let performed = res["performed"] as? Bool {
            return performed
        }
        return (res["status"] as? String) == "success"
    }

    func refreshHistoryState() {
        guard let lib = libHandle else {
            canUndo = false
            canRedo = false
            undoLabel = ""
            redoLabel = ""
            return
        }
        Task.detached(priority: .userInitiated) {
            let state = lib.historyState()
            await MainActor.run { [weak self] in
                guard let self, self.libHandle === lib, let state else { return }
                self.canUndo = state.canUndo
                self.canRedo = state.canRedo
                self.undoLabel = state.undoLabel
                self.redoLabel = state.redoLabel
            }
        }
    }

    func undoLast() {
        guard libHandle != nil else { return }
        guard guardWritableForLibraryMutation() else { return }
        let fallbackLabel = undoLabel
        let pathSnap = libraryPath
        performSerializedWrite(
            operation: { handle, jdir in
                handle.undo(journalDir: jdir)
            },
            onComplete: { st, handle, ok, res, sum in
                if ok && Self.didPerformHistoryStep(res) {
                    if st.libraryKind != .eagleLegacy {
                        st.extendedMeta.reloadFromSQLite()
                    }
                    st.mediaPipeline?.rebindItemIndices(lib: handle)
                    if let sum {
                        st.applySummaryDict(sum, fallbackPath: pathSnap, itemCount: handle.itemCount)
                    } else {
                        st.refreshSummary()
                    }
                    st.runQueryAndLayout()
                    st.loadPrimaryInspector()
                    let lbl = Self.extractHistoryActionLabel(from: res) ?? fallbackLabel
                    st.showToast(
                        lbl.isEmpty
                            ? TroveL10n.t("libio.s2.toast.undone_last", fallback: "已撤销上一次修改")
                            : TroveL10n.f("libio.s2.toast.undone_label", fallback: "已撤销：%@", lbl)
                    )
                } else {
                    st.refreshHistoryState()
                    st.showToast((res?["message"] as? String) ?? TroveL10n.t("libio.s2.toast.nothing_to_undo", fallback: "暂无可撤销操作"))
                }
            }
        )
    }

    func redoLast() {
        guard libHandle != nil else { return }
        guard guardWritableForLibraryMutation() else { return }
        if libraryKind == .eagleLegacy {
            showToast(TroveL10n.t("libio.s2.toast.redo_eagle_unsupported", fallback: "Eagle 兼容库暂不支持重做（迁移为 .trovelib 后可用）"))
            return
        }
        let fallbackLabel = redoLabel
        let pathSnap = libraryPath
        performSerializedWrite(
            operation: { handle, _ in
                handle.redo()
            },
            onComplete: { st, handle, ok, res, sum in
                if ok && Self.didPerformHistoryStep(res) {
                    if st.libraryKind != .eagleLegacy {
                        st.extendedMeta.reloadFromSQLite()
                    }
                    st.mediaPipeline?.rebindItemIndices(lib: handle)
                    if let sum {
                        st.applySummaryDict(sum, fallbackPath: pathSnap, itemCount: handle.itemCount)
                    } else {
                        st.refreshSummary()
                    }
                    st.runQueryAndLayout()
                    st.loadPrimaryInspector()
                    let lbl = Self.extractHistoryActionLabel(from: res) ?? fallbackLabel
                    st.showToast(
                        lbl.isEmpty
                            ? TroveL10n.t("libio.s2.toast.redone_last", fallback: "已重做上一次操作")
                            : TroveL10n.f("libio.s2.toast.redone_label", fallback: "已重做：%@", lbl)
                    )
                } else {
                    st.refreshHistoryState()
                    st.showToast((res?["message"] as? String) ?? TroveL10n.t("libio.s2.toast.nothing_to_redo", fallback: "暂无可重做操作"))
                }
            }
        )
    }

    func saveCurrentFilterAsSmartFolder(name: String) {
        guard libHandle != nil else { return }
        guard guardWritableForLibraryMutation() else { return }
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty else { return }
        guard let condStr = filters.buildConditionsJSON(),
              let data = condStr.data(using: .utf8),
              let conds = try? JSONSerialization.jsonObject(with: data)
        else {
            showToast(TroveL10n.t("libio.s2.toast.smart_folder_need_filter", fallback: "请先开启至少一个结构化筛选条件"))
            return
        }
        let pathSnap = libraryPath
        let params: [String: Any] = ["name": cleanName, "conditions": conds]
        performSerializedWrite(
            operation: { handle, jdir in
                handle.runAction(name: "smartfolder.create", params: params, dryRun: false, journalDir: jdir)
            },
            onComplete: { st, handle, ok, res, sum in
                if ok {
                    if let sum {
                        st.applySummaryDict(sum, fallbackPath: pathSnap, itemCount: handle.itemCount)
                    } else {
                        st.refreshSummary()
                    }
                    st.showToast(TroveL10n.f("libio.s2.toast.smart_folder_saved", fallback: "已保存为智能文件夹「%@」", cleanName))
                } else {
                    st.showToast((res?["message"] as? String) ?? TroveL10n.t("libio.s2.toast.smart_folder_save_failed", fallback: "保存智能文件夹失败"))
                }
            }
        )
    }

    // MARK: - iCloud Drive Sync, Hydration, Eviction, Soft Lease, Migration & Unified Conflicts

    func updateCloudSyncPolicy(_ mutate: (inout ICloudSyncPolicy) -> Void) {
        var next = cloudSyncPolicy
        mutate(&next)
        guard next != cloudSyncPolicy else { return }
        cloudSyncPolicy = next
        next.save()
        mediaPipeline?.syncLightweightPreviews = (libraryKind == .troveManaged && next.syncLightweightPreviews)
        if next.autoSyncSafeOnICloud && libraryKind == .troveManaged && isICloudLibrary && !syncSafeMode && isWritable && !hasSyncConflict {
            setSyncSafeMode(true)
        }
        appendCloudSyncLog(TroveL10n.t("libio.s2.log.policy_updated", fallback: "已更新 iCloud 同步策略"), level: "info", category: "policy")
    }

    func appendCloudSyncLog(_ message: String, level: String = "info", category: String = "sync") {
        let entry = CloudSyncLogEntry(level: level, category: category, message: message)
        cloudSyncLogs.append(entry)
        if cloudSyncLogs.count > 200 {
            cloudSyncLogs.removeFirst(cloudSyncLogs.count - 200)
        }
        let diagLevel: TroveDiagnostics.Level = (level == "error") ? .error : ((level == "warn") ? .warning : .info)
        TroveDiagnostics.shared.log("[iCloud/\(category)] \(message)", level: diagLevel, category: .library)
    }

    func setCloudFilterMode(_ mode: CloudFilterMode) {
        guard cloudFilterMode != mode else { return }
        cloudFilterMode = mode
        runQueryAndLayout()
    }

    func cloudResidency(forItemId itemId: String) -> CloudItemResidency {
        if let progress = cloudHydration.progressByItemId[itemId] {
            return .downloading(progress: progress)
        }
        if let cached = cloudItemResidencyById[itemId] {
            if case .cloudOnly(let bytes) = cached, bytes <= 0,
               let lib = libHandle, let idx = itemIndex(forItemId: itemId),
               let realBytes = lib.itemBrief(itemIdx: idx)?.size, realBytes > 0
            {
                return .cloudOnly(bytes: Int64(realBytes))
            }
            return cached
        }
        guard isICloudLibrary, let lib = libHandle, let idx = itemIndex(forItemId: itemId) else {
            return .localOnly
        }
        let path = lib.originalPath(itemIdx: idx) ?? lib.thumbPath(itemIdx: idx) ?? ""
        if path.isEmpty { return .localOnly }
        if cloudProvider.isDataless(path: path) {
            let bytes = Int64(lib.itemBrief(itemIdx: idx)?.size ?? 0)
            return .cloudOnly(bytes: bytes)
        }
        return .downloadedSynced
    }

    func cloudResidency(forItemIdx idx: UInt32) -> CloudItemResidency {
        guard let lib = libHandle, let iid = lib.itemId(itemIdx: idx), !iid.isEmpty else {
            return .localOnly
        }
        return cloudResidency(forItemId: iid)
    }

    func refreshDiscoveredICloudLibraries() {
        let provider = cloudProvider
        Task.detached(priority: .utility) {
            let found = provider.discoverCloudLibraries()
            await MainActor.run { [weak self] in
                guard let self else { return }
                if self.discoveredICloudLibraries != found {
                    self.discoveredICloudLibraries = found
                }
            }
        }
    }

    func refreshCloudStatus(silent: Bool = false) {
        cloudStatusRefreshTask?.cancel()
        guard let lib = libHandle, !libraryPath.isEmpty else {
            if cloudSyncState != .local { cloudSyncState = .local }
            if cloudStorageSummary != .empty { cloudStorageSummary = .empty }
            if !cloudConflictVersions.isEmpty { cloudConflictVersions = [] }
            if cloudOnlyCount != 0 { cloudOnlyCount = 0 }
            return
        }

        if isApplePhotosLibrary {
            refreshApplePhotosResidencyFromStore()
            return
        }

        let pathSnap = libraryPath
        let kindSnap = libraryKind
        let provider = cloudProvider
        let leaseMgr = cloudSoftLease
        let isPaused = isCloudSyncPaused
        let activeDownloadsCount = cloudHydration.activeItemIds.count

        cloudStatusRefreshTask = Task.detached(priority: .utility) {
            let libURL = URL(fileURLWithPath: pathSnap, isDirectory: true).standardizedFileURL
            let accountAvailable = provider.isAccountAvailable
            let isUbiq = provider.isUbiquitousPath(libURL)
            let statusSnap = lib.syncStatus()
            let datalessStats = (isUbiq || statusSnap?.isCloudPath == true) ? lib.syncDatalessStats() : nil

            let catalogURL = libURL.appendingPathComponent("catalog.sqlite")
            var conflictVersions: [CloudVersionDescriptor] = []
            if kindSnap == .troveManaged && isUbiq {
                if FileManager.default.fileExists(atPath: catalogURL.path) {
                    conflictVersions.append(contentsOf: provider.unresolvedConflictVersions(at: catalogURL))
                }
                conflictVersions.append(contentsOf: provider.unresolvedConflictVersions(at: libURL))
            }

            let peerLease: CloudSoftLeaseInfo? = (kindSnap == .troveManaged && isUbiq)
                ? leaseMgr.checkPeerLease(libraryURL: libURL)
                : nil

            let previewBytes: Int64 = (kindSnap == .troveManaged)
                ? ICloudPlatformService.lightweightPreviewsDiskBytes(libraryPath: pathSnap)
                : 0
            let conflictVersionsSnap = conflictVersions

            await MainActor.run { [weak self] in
                guard let self, self.libHandle === lib, self.libraryPath == pathSnap else { return }

                var nextSummary = self.summary
                let effectiveCloudPath = isUbiq || (statusSnap?.isCloudPath ?? false)
                nextSummary.isCloudSyncedPath = effectiveCloudPath
                if let prov = statusSnap?.cloudProvider, !prov.isEmpty {
                    nextSummary.cloudProviderName = prov
                } else if isUbiq {
                    nextSummary.cloudProviderName = "iCloud Drive"
                } else if !effectiveCloudPath {
                    nextSummary.cloudProviderName = "Local"
                }
                nextSummary.isICloudLibrary = isUbiq || nextSummary.cloudProviderName.lowercased().contains("icloud")

                if let statusSnap {
                    nextSummary.syncSafeMode = statusSnap.syncSafeMode
                    nextSummary.hasSyncConflict = statusSnap.hasSyncConflict || !conflictVersionsSnap.isEmpty
                    nextSummary.syncConflictFiles = statusSnap.conflictFiles
                    if let host = statusSnap.lastWriterHost, !host.isEmpty {
                        nextSummary.lastWriterHostName = host
                    }
                    if let ts = statusSnap.lastWriterTsMs {
                        nextSummary.lastWriterTimestampMs = ts
                    }
                } else if !conflictVersionsSnap.isEmpty {
                    nextSummary.hasSyncConflict = true
                }

                // Recompute writability and top-level CloudSyncState in one coalesced pass.
                let totalConflicts = nextSummary.syncConflictFiles.count + conflictVersionsSnap.count
                let nextSyncState: CloudSyncState
                if nextSummary.hasSyncConflict || totalConflicts > 0 {
                    nextSummary.isWritable = false
                    nextSyncState = .conflicted(max(1, totalConflicts))
                } else if let peerLease {
                    nextSummary.isWritable = false
                    nextSyncState = .leaseContended(peerLease)
                } else if self.isHydratingLibraryIndex {
                    nextSummary.isWritable = false
                    nextSyncState = self.cloudSyncState
                } else if isPaused {
                    nextSyncState = .offlineOrPaused(TroveL10n.t("libio.s2.sync.paused_reason", fallback: "已暂停自动云端同步刷新"))
                } else if nextSummary.isICloudLibrary && !accountAvailable {
                    nextSyncState = .offlineOrPaused(TroveL10n.t("libio.s2.sync.not_signed_in", fallback: "当前未登录 iCloud 账号"))
                } else if !nextSummary.isICloudLibrary {
                    nextSyncState = .local
                } else if self.cloudHydration.isHydrating {
                    nextSyncState = .transferring(activeDownloads: self.cloudHydration.activeItemIds.count, activeUploads: 0)
                } else {
                    nextSyncState = .idleSynced
                }

                if self.summary != nextSummary {
                    self.summary = nextSummary
                }
                if self.cloudConflictVersions != conflictVersionsSnap {
                    self.cloudConflictVersions = conflictVersionsSnap
                }
                if self.cloudSoftLeasePeer != peerLease {
                    self.cloudSoftLeasePeer = peerLease
                }

                // Update residency cache from fast Rust SF_DATALESS scan without triggering any download.
                let prevStorage = self.cloudStorageSummary
                let nextStorage: CloudStorageSummary
                if let stats = datalessStats {
                    let evictedSet = Set(stats.evictedItemIds)
                    var nextMap = self.cloudItemResidencyById
                    // Clear stale cloudOnly markers for items that have since been hydrated locally
                    for (iid, prev) in nextMap {
                        if case .cloudOnly = prev, !evictedSet.contains(iid), !self.cloudHydration.activeItemIds.contains(iid) {
                            nextMap[iid] = .downloadedSynced
                        }
                    }
                    for iid in stats.evictedItemIds where !self.cloudHydration.activeItemIds.contains(iid) {
                        if case .cloudOnly(let prevBytes) = nextMap[iid], prevBytes > 0 { continue }
                        let itemBytes: Int64 = self.itemIndex(forItemId: iid)
                            .flatMap { lib.itemBrief(itemIdx: $0)?.size }
                            .map { Int64($0) } ?? 0
                        nextMap[iid] = .cloudOnly(bytes: itemBytes)
                    }
                    if self.cloudItemResidencyById != nextMap {
                        self.cloudItemResidencyById = nextMap
                    }
                    if self.cloudOnlyCount != stats.evictedCount {
                        self.cloudOnlyCount = stats.evictedCount
                    }
                    let candidate = CloudStorageSummary(
                        isCloudLibrary: nextSummary.isICloudLibrary,
                        cloudProviderName: nextSummary.cloudProviderName,
                        isAccountAvailable: accountAvailable,
                        localItemCount: stats.localCount,
                        localBytes: stats.localBytes,
                        cloudOnlyItemCount: stats.evictedCount,
                        cloudOnlyBytes: stats.evictedBytes,
                        downloadingItemCount: self.cloudHydration.activeItemIds.count,
                        uploadingItemCount: 0,
                        conflictCount: totalConflicts,
                        lightweightPreviewBytes: previewBytes,
                        lastSyncedAt: silent ? prevStorage.lastSyncedAt : Date()
                    )
                    nextStorage = (silent && candidate == prevStorage) ? prevStorage : CloudStorageSummary(
                        isCloudLibrary: candidate.isCloudLibrary,
                        cloudProviderName: candidate.cloudProviderName,
                        isAccountAvailable: candidate.isAccountAvailable,
                        localItemCount: candidate.localItemCount,
                        localBytes: candidate.localBytes,
                        cloudOnlyItemCount: candidate.cloudOnlyItemCount,
                        cloudOnlyBytes: candidate.cloudOnlyBytes,
                        downloadingItemCount: candidate.downloadingItemCount,
                        uploadingItemCount: candidate.uploadingItemCount,
                        conflictCount: candidate.conflictCount,
                        lightweightPreviewBytes: candidate.lightweightPreviewBytes,
                        lastSyncedAt: Date()
                    )
                } else {
                    if self.cloudOnlyCount != 0 {
                        self.cloudOnlyCount = 0
                    }
                    let candidate = CloudStorageSummary(
                        isCloudLibrary: nextSummary.isICloudLibrary,
                        cloudProviderName: nextSummary.cloudProviderName,
                        isAccountAvailable: accountAvailable,
                        localItemCount: nextSummary.aliveCount,
                        localBytes: Int64(nextSummary.aliveBytes),
                        cloudOnlyItemCount: 0,
                        cloudOnlyBytes: 0,
                        downloadingItemCount: activeDownloadsCount,
                        uploadingItemCount: 0,
                        conflictCount: totalConflicts,
                        lightweightPreviewBytes: previewBytes,
                        lastSyncedAt: silent ? prevStorage.lastSyncedAt : (nextSummary.isICloudLibrary ? Date() : nil)
                    )
                    nextStorage = (silent && candidate == prevStorage) ? prevStorage : CloudStorageSummary(
                        isCloudLibrary: candidate.isCloudLibrary,
                        cloudProviderName: candidate.cloudProviderName,
                        isAccountAvailable: candidate.isAccountAvailable,
                        localItemCount: candidate.localItemCount,
                        localBytes: candidate.localBytes,
                        cloudOnlyItemCount: candidate.cloudOnlyItemCount,
                        cloudOnlyBytes: candidate.cloudOnlyBytes,
                        downloadingItemCount: candidate.downloadingItemCount,
                        uploadingItemCount: candidate.uploadingItemCount,
                        conflictCount: candidate.conflictCount,
                        lightweightPreviewBytes: candidate.lightweightPreviewBytes,
                        lastSyncedAt: nextSummary.isICloudLibrary ? Date() : nil
                    )
                }
                if self.cloudStorageSummary != nextStorage {
                    self.cloudStorageSummary = nextStorage
                }
                if self.cloudSyncState != nextSyncState {
                    self.cloudSyncState = nextSyncState
                }

                if !silent {
                    self.appendCloudSyncLog(
                        TroveL10n.f(
                            "libio.s2.log.status_refreshed",
                            fallback: "已刷新云同步状态（本地 %lld 项 · 仅云端 %lld 项 · 冲突 %lld）",
                            self.cloudStorageSummary.localItemCount,
                            self.cloudOnlyCount,
                            totalConflicts
                        ),
                        level: "info",
                        category: "status"
                    )
                }
            }
        }
    }

    func handleCloudStoreResumed(_ outcome: SyncStoreResumeResult?, reason: String) {
        guard let lib = libHandle else { return }
        if let outcome {
            if outcome.hasSyncConflict {
                hasSyncConflict = true
                syncConflictFiles = outcome.conflictFiles
                isWritable = false
                cloudSyncState = .conflicted(max(1, outcome.conflictFiles.count + cloudConflictVersions.count))
                appendCloudSyncLog(
                    TroveL10n.f("libio.s2.log.remote_conflict_detected", fallback: "远端同步完成后检测到冲突（%@）", reason),
                    level: "warn",
                    category: "conflict"
                )
                showToast(
                    TroveL10n.t("libio.s2.toast.icloud_conflict_ro", fallback: "检测到 iCloud 同步冲突，已进入只读保护"),
                    severity: .warning,
                    viewActionTitle: TroveL10n.t("libio.s2.action.resolve_conflict", fallback: "处理冲突")
                ) { [weak self] in
                    self?.activeBatchSheet = .syncConflict
                }
            } else if outcome.reloaded || outcome.inodeChanged || outcome.dataVersionChanged {
                cloudSyncState = .remoteReloading
                appendCloudSyncLog(
                    TroveL10n.f("libio.s2.log.remote_db_update", fallback: "已接收来自其他 Mac 的数据库更新（%@，条目 %lld）", reason, outcome.itemCount),
                    level: "info",
                    category: "presenter"
                )
                if libraryKind != .eagleLegacy {
                    extendedMeta.reloadFromSQLite()
                }
                faceEngine.syncPeopleMapToLibrary(lib)
                refreshSummary()
                mediaPipeline?.rebindItemIndices(lib: lib)
                runQueryAndLayout()
                loadPrimaryInspector()
                wallView?.requestRender()
                listView?.syncState()
                showToast(TroveL10n.t("libio.s2.toast.remote_update_synced", fallback: "已同步来自其他设备的更新"))
            }
        }
        refreshCloudStatus(silent: true)
    }

    func handleCloudExternalChange() {
        guard let lib = libHandle, !isCloudSyncPaused else { return }
        let wq = writeQueue
        Task.detached(priority: .userInitiated) {
            let outcome = await withCheckedContinuation { (cont: CheckedContinuation<SyncStoreResumeResult?, Never>) in
                wq.async {
                    cont.resume(returning: lib.syncReopenIfReplaced())
                }
            }
            await MainActor.run { [weak self] in
                guard let self, self.libHandle === lib else { return }
                self.handleCloudStoreResumed(outcome, reason: "presentedItemDidChange")
            }
        }
    }

    @discardableResult
    func hydrateItem(id: String) async -> Bool {
        guard let lib = libHandle, let idx = itemIndex(forItemId: id),
              let origPath = lib.originalPath(itemIdx: idx), !origPath.isEmpty
        else { return false }

        if let apLocalId = ApplePhotosURI.localIdentifier(from: origPath) {
            return await hydrateApplePhotosItem(id: id, localId: apLocalId, version: .edited)
        }

        let url = URL(fileURLWithPath: origPath)
        if !cloudProvider.isDataless(path: origPath) {
            cloudItemResidencyById[id] = cloudProvider.residency(for: origPath)
            return true
        }

        cloudSyncState = .transferring(activeDownloads: max(1, cloudHydration.activeItemIds.count + 1), activeUploads: 0)
        appendCloudSyncLog(
            TroveL10n.f("libio.s2.log.hydrate_start", fallback: "开始按需下载素材：%@", url.lastPathComponent),
            level: "info",
            category: "hydrate"
        )

        let ok = await cloudHydration.hydrate(
            itemId: id,
            url: url,
            provider: cloudProvider
        ) { [weak self] itemId, residency in
            guard let self else { return }
            self.cloudItemResidencyById[itemId] = residency
            self.wallView?.requestRender()
            self.listView?.syncState()
        }

        if ok {
            cloudOnlyCount = max(0, cloudOnlyCount - 1)
            scheduleL0BakeForItems(lib: lib, itemIds: [id])
            if primarySelectedIndex == idx {
                loadPrimaryInspector()
            }
            appendCloudSyncLog(
                TroveL10n.f("libio.s2.log.hydrate_done", fallback: "素材已下载到本地：%@", url.lastPathComponent),
                level: "info",
                category: "hydrate"
            )
        } else {
            appendCloudSyncLog(
                TroveL10n.f("libio.s2.log.hydrate_failed", fallback: "下载素材失败或已取消：%@", url.lastPathComponent),
                level: "warn",
                category: "hydrate"
            )
        }
        refreshCloudStatus(silent: true)
        return ok
    }

    @discardableResult
    func hydrateItems(ids: [String]) async -> (succeeded: Int, failed: Int) {
        guard let lib = libHandle, !ids.isEmpty else { return (0, 0) }
        if isApplePhotosLibrary {
            var apTargets: [(id: String, localId: String)] = []
            for iid in ids {
                if let idx = itemIndex(forItemId: iid),
                   let origPath = lib.originalPath(itemIdx: idx),
                   let localId = ApplePhotosURI.localIdentifier(from: origPath),
                   cloudResidency(forItemId: iid).isCloudOnly
                {
                    apTargets.append((iid, localId))
                }
            }
            guard !apTargets.isEmpty else {
                showToast(TroveL10n.t("libio.s2.toast.photos_all_local", fallback: "所选照片原片均已在本地"))
                return (ids.count, 0)
            }
            return await hydrateApplePhotosItems(targets: apTargets, version: .edited)
        }
        var targets: [(itemId: String, url: URL)] = []
        targets.reserveCapacity(ids.count)
        for iid in ids {
            if let idx = itemIndex(forItemId: iid),
               let origPath = lib.originalPath(itemIdx: idx), !origPath.isEmpty,
               cloudProvider.isDataless(path: origPath)
            {
                targets.append((iid, URL(fileURLWithPath: origPath)))
            }
        }
        guard !targets.isEmpty else {
            showToast(TroveL10n.t("libio.s2.toast.items_all_local", fallback: "所选素材均已在本地"))
            return (ids.count, 0)
        }

        cloudSyncState = .transferring(activeDownloads: targets.count, activeUploads: 0)
        appendCloudSyncLog(
            TroveL10n.f("libio.s2.log.batch_hydrate_start", fallback: "开始批量下载 %lld 项云端素材…", targets.count),
            level: "info",
            category: "hydrate"
        )
        showToast(TroveL10n.f("libio.s2.toast.hydrating_count", fallback: "正在从 iCloud 下载 %lld 项素材…", targets.count))

        let res = await cloudHydration.hydrateBatch(
            items: targets,
            provider: cloudProvider
        ) { [weak self] itemId, residency in
            guard let self else { return }
            self.cloudItemResidencyById[itemId] = residency
            self.wallView?.requestRender()
            self.listView?.syncState()
        }

        if res.succeeded > 0 {
            let hydratedIds = targets.map(\.itemId)
            scheduleL0BakeForItems(lib: lib, itemIds: hydratedIds)
            loadPrimaryInspector()
        }
        if res.failed == 0 {
            showToast(TroveL10n.f("libio.s2.toast.hydrated_count", fallback: "已从 iCloud 下载 %lld 项素材", res.succeeded))
        } else {
            showToast(
                TroveL10n.f("libio.s2.toast.hydrated_partial", fallback: "下载完成：成功 %lld 项，失败 %lld 项", res.succeeded, res.failed),
                severity: .warning
            )
        }
        appendCloudSyncLog(
            TroveL10n.f("libio.s2.log.batch_hydrate_done", fallback: "批量下载结束：成功 %lld，失败 %lld", res.succeeded, res.failed),
            level: res.failed == 0 ? "info" : "warn",
            category: "hydrate"
        )
        refreshCloudStatus(silent: true)
        return res
    }

    func cancelHydration(ids: [String]) {
        if ids.isEmpty {
            cloudHydration.cancelAll(provider: cloudProvider)
            appendCloudSyncLog(
                TroveL10n.t("libio.s2.log.hydrate_cancelled_all", fallback: "已取消全部正在进行的 iCloud 下载任务"),
                level: "info",
                category: "hydrate"
            )
        } else {
            cloudHydration.cancel(itemIds: ids, provider: cloudProvider)
            appendCloudSyncLog(
                TroveL10n.f("libio.s2.log.hydrate_cancelled_count", fallback: "已取消 %lld 项 iCloud 下载任务", ids.count),
                level: "info",
                category: "hydrate"
            )
        }
        refreshCloudStatus(silent: true)
    }

    @discardableResult
    func evictItems(ids: [String]) async -> (evicted: Int, skipped: Int, firstError: String?) {
        guard let lib = libHandle, !ids.isEmpty else { return (0, 0, nil) }
        guard isICloudLibrary else {
            let msg = TroveL10n.t("libio.s2.toast.evict_not_icloud", fallback: "当前资源库不在 iCloud Drive 中，无法释放本地空间")
            showToast(msg, severity: .warning)
            return (0, ids.count, msg)
        }

        var targets: [(itemId: String, url: URL, size: Int64)] = []
        targets.reserveCapacity(ids.count)
        for iid in ids {
            if let idx = itemIndex(forItemId: iid),
               let origPath = lib.originalPath(itemIdx: idx), !origPath.isEmpty
            {
                let sz = Int64(lib.itemBrief(itemIdx: idx)?.size ?? 0)
                targets.append((iid, URL(fileURLWithPath: origPath), sz))
            }
        }
        guard !targets.isEmpty else { return (0, ids.count, nil) }

        let provider = cloudProvider
        let outcome: (evictedIds: [(String, Int64)], skipped: Int, firstError: String?) = await Task.detached(priority: .userInitiated) {
            var evictedIds: [(String, Int64)] = []
            var skipped = 0
            var firstErr: String? = nil
            for entry in targets {
                do {
                    try provider.evictLocalCopy(url: entry.url)
                    evictedIds.append((entry.itemId, entry.size))
                } catch {
                    skipped += 1
                    if firstErr == nil {
                        firstErr = error.localizedDescription
                    }
                }
            }
            return (evictedIds, skipped, firstErr)
        }.value

        for (iid, sz) in outcome.evictedIds {
            cloudItemResidencyById[iid] = .cloudOnly(bytes: sz)
        }
        wallView?.requestRender()
        listView?.syncState()
        refreshCloudStatus(silent: true)

        if outcome.evictedIds.count > 0 && outcome.skipped == 0 {
            showToast(TroveL10n.f("libio.s2.toast.evicted_all", fallback: "已释放 %lld 项素材的本地空间（原件安全保留在 iCloud）", outcome.evictedIds.count))
        } else if outcome.evictedIds.count > 0 {
            showToast(
                TroveL10n.f("libio.s2.toast.evicted_partial", fallback: "已释放 %lld 项，跳过 %lld 项：%@", outcome.evictedIds.count, outcome.skipped, outcome.firstError ?? ""),
                severity: .warning
            )
        } else if let err = outcome.firstError {
            showToast(err, severity: .warning)
        }
        appendCloudSyncLog(
            TroveL10n.f("libio.s2.log.evict_done", fallback: "释放本地副本完成：成功 %lld，跳过 %lld", outcome.evictedIds.count, outcome.skipped),
            level: outcome.firstError == nil ? "info" : "warn",
            category: "evict"
        )
        return (outcome.evictedIds.count, outcome.skipped, outcome.firstError)
    }

    func hydrateAllCloudOnly() {
        guard let lib = libHandle else { return }
        Task { @MainActor [weak self, weak lib] in
            guard let self, let lib, self.libHandle === lib else { return }
            let stats = await Task.detached(priority: .userInitiated) {
                lib.syncDatalessStats()
            }.value
            let ids = stats?.evictedItemIds ?? []
            guard !ids.isEmpty else {
                self.showToast(TroveL10n.t("libio.s2.toast.no_cloud_only_items", fallback: "当前资源库没有仅在云端的素材"))
                return
            }
            _ = await self.hydrateItems(ids: ids)
        }
    }

    func evictAllUploaded() {
        guard let lib = libHandle else { return }
        guard isICloudLibrary else {
            showToast(TroveL10n.t("libio.s2.toast.not_in_icloud", fallback: "当前资源库不在 iCloud Drive 中"), severity: .warning)
            return
        }
        Task { @MainActor [weak self, weak lib] in
            guard let self, let lib, self.libHandle === lib else { return }
            let allIds = await Task.detached(priority: .userInitiated) {
                lib.allItemIds().filter { !$0.isEmpty }
            }.value
            _ = await self.evictItems(ids: allIds)
        }
    }

    func takeOverCloudSoftLease() {
        guard let lib = libHandle, !libraryPath.isEmpty, libraryKind == .troveManaged else { return }
        let libURL = URL(fileURLWithPath: libraryPath, isDirectory: true).standardizedFileURL
        let prevPeer = cloudSoftLeasePeer?.hostName ?? TroveL10n.t("libio.s2.lease.other_device", fallback: "其他设备")
        let leaseMgr = cloudSoftLease
        let wq = writeQueue

        Task.detached(priority: .userInitiated) {
            let outcome = await withCheckedContinuation { (cont: CheckedContinuation<SyncStoreResumeResult?, Never>) in
                wq.async {
                    let res = lib.syncReopenIfReplaced()
                    leaseMgr.forceTakeOver(libraryURL: libURL)
                    _ = lib.syncSetDeviceInfo(deviceId: leaseMgr.deviceId, hostName: leaseMgr.hostName)
                    cont.resume(returning: res)
                }
            }
            await MainActor.run { [weak self] in
                guard let self, self.libHandle === lib else { return }
                self.cloudSoftLeasePeer = nil
                self.handleCloudStoreResumed(outcome, reason: "leaseTakeOver")
                self.refreshWritableStatus(silent: true)
                self.appendCloudSyncLog(
                    TroveL10n.f("libio.s2.log.lease_taken_over", fallback: "已手动接管来自「%@」的写入租约", prevPeer),
                    level: "warn",
                    category: "lease"
                )
                self.showToast(TroveL10n.t("libio.s2.toast.lease_taken_over", fallback: "已接管写入权限并刷新最新索引"))
            }
        }
    }

    func togglePauseCloudSync() {
        isCloudSyncPaused.toggle()
        if isCloudSyncPaused {
            cloudHydration.cancelAll(provider: cloudProvider)
            cloudSyncState = .offlineOrPaused(TroveL10n.t("libio.s2.sync.paused_reason", fallback: "已暂停自动云端同步刷新"))
            appendCloudSyncLog(TroveL10n.t("libio.s2.log.sync_paused", fallback: "用户已暂停自动云端同步监听"), level: "info", category: "sync")
            showToast(TroveL10n.t("libio.s2.toast.sync_paused", fallback: "已暂停 iCloud 自动同步监听"))
        } else {
            appendCloudSyncLog(TroveL10n.t("libio.s2.log.sync_resumed", fallback: "用户已恢复自动云端同步监听"), level: "info", category: "sync")
            handleCloudExternalChange()
            showToast(TroveL10n.t("libio.s2.toast.sync_resumed", fallback: "已恢复 iCloud 同步监听"))
        }
    }

    @discardableResult
    func migrateActiveLibrary(
        toICloud: Bool,
        destinationDir: URL? = nil,
        keepSourceBackup: Bool = true
    ) async -> Result<URL, ICloudPlatformError> {
        guard let lib = libHandle, !libraryPath.isEmpty else {
            return .failure(.migrationFailed(TroveL10n.t("libio.s2.err.open_library_first", fallback: "请先打开一个资源库")))
        }
        guard libraryKind == .troveManaged else {
            let err = ICloudPlatformError.migrationFailed(
                TroveL10n.t("libio.s2.err.migrate_native_only", fallback: "仅原生 .trovelib 资源库支持直接迁移至 iCloud Drive")
            )
            showToast(err.localizedDescription, severity: .warning)
            return .failure(err)
        }
        guard !hasSyncConflict && cloudConflictVersions.isEmpty else {
            let err = ICloudPlatformError.migrationFailed(
                TroveL10n.t("libio.s2.err.migrate_resolve_conflict_first", fallback: "请先解决当前同步冲突后再执行迁移")
            )
            showToast(err.localizedDescription, severity: .warning)
            return .failure(err)
        }

        let targetParent: URL
        if let destinationDir {
            targetParent = destinationDir.standardizedFileURL
        } else if toICloud {
            guard let icloudRoot = cloudProvider.defaultTroveCloudFolderURL else {
                let err = ICloudPlatformError.cloudUnavailable(
                    TroveL10n.t("libio.s2.err.icloud_dir_unavailable", fallback: "未检测到可用的 iCloud Drive 目录，请确认已在系统设置中开启 iCloud Drive")
                )
                showToast(err.localizedDescription, severity: .warning)
                return .failure(err)
            }
            targetParent = icloudRoot
        } else {
            targetParent = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Pictures/Trove", isDirectory: true)
        }

        let sourceURL = URL(fileURLWithPath: libraryPath, isDirectory: true).standardizedFileURL
        let expectedItems = totalItems
        let stateDir = TrovePaths.stateRoot().path
        let wq = writeQueue

        appendCloudSyncLog(
            TroveL10n.f(
                "libio.s2.log.migrate_start",
                fallback: "开始迁移资源库「%@」→ %@（保留备份：%@）",
                sourceURL.lastPathComponent,
                targetParent.path,
                keepSourceBackup ? TroveL10n.t("libio.s2.common.yes", fallback: "是") : TroveL10n.t("libio.s2.common.no", fallback: "否")
            ),
            level: "info",
            category: "migrate"
        )

        let result = await cloudMigrator.migrateManagedLibrary(
            sourceURL: sourceURL,
            destinationParentURL: targetParent,
            targetIsICloud: toICloud,
            keepSourceBackup: keepSourceBackup,
            expectedItemCount: expectedItems,
            stateDir: stateDir,
            onOpenUI: { [weak self] in
                self?.openBatchSheet(.cloudMove)
            },
            beforeCopyPrepare: { [weak self, weak lib] in
                guard let self, let lib, self.libHandle === lib else { return false }
                self.extendedMeta.flushSync()
                self.backgroundAIQueue.cancelAll()
                self.cloudHydration.cancelAll(provider: self.cloudProvider)
                WorkspaceWindowManager.shared.unregisterCloudPresenter(for: self)
                if self.isICloudLibrary {
                    self.cloudSoftLease.release(libraryURL: sourceURL)
                }
                let ok: Bool = await withCheckedContinuation { cont in
                    wq.async {
                        if toICloud {
                            _ = lib.workflowMutate(op: "library.set_sync_safe_mode", payload: ["enabled": true])
                        }
                        _ = lib.checkpoint(truncate: true)
                        let susp = lib.syncSuspendStore()
                        cont.resume(returning: susp?.ok ?? true)
                    }
                }
                return ok
            },
            onAbortRestoreSource: { [weak self, weak lib] in
                guard let self, let lib, self.libHandle === lib else { return }
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    wq.async {
                        _ = lib.syncResumeStore()
                        cont.resume()
                    }
                }
                if self.isICloudLibrary {
                    WorkspaceWindowManager.shared.registerCloudPresenter(for: self, libraryURL: sourceURL)
                }
            }
        )

        switch result {
        case .success(let newURL):
            cloudMigrator.phase = .switching
            cloudMigrator.progress = 0.96
            cloudMigrator.detailText = TroveL10n.t("libio.s2.migrate.detail.switching", fallback: "正在切换至新位置并保持索引与缩略图缓存绑定…")
            let newPath = newURL.path
            let reopened: Bool = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                openLibrary(path: newPath) { opened in
                    cont.resume(returning: opened)
                }
            }
            guard reopened else {
                let err = ICloudPlatformError.migrationFailed(
                    TroveL10n.f("libio.s2.migrate.err.reopen_failed", fallback: "资源库已迁移至 %@，但自动重新打开失败，请手动打开目标位置", newPath)
                )
                cloudMigrator.phase = .failed(err.localizedDescription)
                cloudMigrator.progress = 0
                cloudMigrator.detailText = err.localizedDescription
                cloudMigrator.finishMigrationSchedulerTask()
                appendCloudSyncLog(
                    TroveL10n.f("libio.s2.log.migrate_reopen_failed", fallback: "迁移后重新打开目标库失败：%@", newPath),
                    level: "error",
                    category: "migrate"
                )
                showToast(err.localizedDescription, severity: .warning)
                return .failure(err)
            }
            cloudMigrator.phase = .completed(destinationPath: newPath)
            cloudMigrator.progress = 1.0
            cloudMigrator.detailText = TroveL10n.f("libio.s2.migrate.detail.done", fallback: "迁移完成：%@", newURL.lastPathComponent)
            cloudMigrator.finishMigrationSchedulerTask()
            refreshDiscoveredICloudLibraries()
            appendCloudSyncLog(
                TroveL10n.f("libio.s2.log.migrate_succeeded", fallback: "资源库迁移成功并已切换至：%@", newPath),
                level: "info",
                category: "migrate"
            )
            showToast(
                toICloud
                    ? TroveL10n.t("libio.s2.toast.migrated_to_icloud", fallback: "已将资源库安全迁移至 iCloud Drive")
                    : TroveL10n.t("libio.s2.toast.migrated_to_local", fallback: "已将资源库迁回本地磁盘")
            )
            return .success(newURL)

        case .failure(let err):
            appendCloudSyncLog(
                TroveL10n.f("libio.s2.log.migrate_incomplete", fallback: "资源库迁移未完成：%@", err.localizedDescription),
                level: "warn",
                category: "migrate"
            )
            showToast(err.localizedDescription, severity: .warning)
            return .failure(err)
        }
    }

    nonisolated static func cleanupConflictStageDirectory() {
        let stageDir = TrovePaths.conflictStageDir()
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: stageDir, includingPropertiesForKeys: nil) else {
            return
        }
        for entry in entries {
            try? fm.removeItem(at: entry)
        }
    }

    nonisolated private static func stagedConflictFileName(
        index: Int,
        version: CloudVersionDescriptor,
        isPackage: Bool
    ) -> String {
        let safeHost = (version.savingComputerName ?? "iCloud")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
            .replacingOccurrences(of: " ", with: "_")
        let prefix = isPackage ? "package_nsfv" : "catalog_nsfv"
        return "\(prefix)_\(index)_\(safeHost).sqlite"
    }

    nonisolated private static func collectUnresolvedNSFileVersions(
        libURL: URL,
        catalogURL: URL,
        provider: CloudStorageProvider
    ) -> (catalog: [CloudVersionDescriptor], package: [CloudVersionDescriptor], combined: [CloudVersionDescriptor]) {
        let fm = FileManager.default
        let catalogVersions: [CloudVersionDescriptor] = fm.fileExists(atPath: catalogURL.path)
            ? provider.unresolvedConflictVersions(at: catalogURL)
            : []
        let packageVersions: [CloudVersionDescriptor] = provider.unresolvedConflictVersions(at: libURL)
        var combined: [CloudVersionDescriptor] = []
        var seenIds = Set<String>()
        for ver in catalogVersions where seenIds.insert(ver.id).inserted {
            combined.append(ver)
        }
        for ver in packageVersions where seenIds.insert(ver.id).inserted {
            combined.append(ver)
        }
        return (catalogVersions, packageVersions, combined)
    }

    nonisolated private static func stageNSFileVersionForSQLite(
        _ ver: CloudVersionDescriptor,
        to dst: URL,
        provider: CloudStorageProvider
    ) -> String? {
        let fm = FileManager.default
        var srcIsDir: ObjCBool = false
        let descriptorToStage: CloudVersionDescriptor
        if fm.fileExists(atPath: ver.fileURL.path, isDirectory: &srcIsDir), srcIsDir.boolValue {
            let pkgCatalog = ver.fileURL.appendingPathComponent("catalog.sqlite")
            var catIsDir: ObjCBool = false
            guard fm.fileExists(atPath: pkgCatalog.path, isDirectory: &catIsDir), !catIsDir.boolValue else {
                return nil
            }
            descriptorToStage = CloudVersionDescriptor(
                id: ver.id,
                fileURL: pkgCatalog,
                targetPath: ver.targetPath,
                displayName: ver.displayName,
                savingComputerName: ver.savingComputerName,
                modificationDate: ver.modificationDate,
                byteSize: ver.byteSize,
                isConflict: ver.isConflict,
                isResolved: ver.isResolved,
                isNSFileVersion: ver.isNSFileVersion
            )
        } else {
            descriptorToStage = ver
        }

        guard (try? provider.stageConflictVersion(descriptorToStage, to: dst)) != nil else {
            return nil
        }
        var dstIsDir: ObjCBool = false
        guard fm.fileExists(atPath: dst.path, isDirectory: &dstIsDir), !dstIsDir.boolValue else {
            try? fm.removeItem(at: dst)
            return nil
        }
        return dst.path
    }

    func inspectUnifiedConflicts() async -> SyncConflictInspectReport? {
        guard let lib = libHandle, !libraryPath.isEmpty else { return nil }
        let libURL = URL(fileURLWithPath: libraryPath, isDirectory: true).standardizedFileURL
        let provider = cloudProvider
        let kindSnap = libraryKind

        return await Task.detached(priority: .userInitiated) {
            Self.cleanupConflictStageDirectory()
            var stagedPaths: [String] = []
            var nsfvVersions: [CloudVersionDescriptor] = []
            if kindSnap == .troveManaged && provider.isUbiquitousPath(libURL) {
                let catalogURL = libURL.appendingPathComponent("catalog.sqlite")
                let collected = Self.collectUnresolvedNSFileVersions(
                    libURL: libURL,
                    catalogURL: catalogURL,
                    provider: provider
                )
                nsfvVersions = collected.combined
                let stageDir = TrovePaths.conflictStageDir()
                for (idx, ver) in collected.catalog.enumerated() {
                    let dst = stageDir.appendingPathComponent(
                        Self.stagedConflictFileName(index: idx, version: ver, isPackage: false)
                    )
                    if let path = Self.stageNSFileVersionForSQLite(ver, to: dst, provider: provider) {
                        stagedPaths.append(path)
                    }
                }
                for (idx, ver) in collected.package.enumerated() {
                    let dst = stageDir.appendingPathComponent(
                        Self.stagedConflictFileName(index: idx, version: ver, isPackage: true)
                    )
                    if let path = Self.stageNSFileVersionForSQLite(ver, to: dst, provider: provider) {
                        stagedPaths.append(path)
                    }
                }
            }
            let report = lib.inspectSyncConflicts(extraConflictPaths: stagedPaths)
            let versionsSnap = nsfvVersions
            await MainActor.run { [weak self] in
                guard let self, self.libHandle === lib else { return }
                self.cloudConflictVersions = versionsSnap
                if let report {
                    self.hasSyncConflict = report.hasConflict || !versionsSnap.isEmpty
                    self.syncConflictFiles = report.conflictFiles
                } else {
                    self.hasSyncConflict = !versionsSnap.isEmpty
                }
            }
            return report
        }.value
    }

    @discardableResult
    func resolveUnifiedConflicts(
        strategy: String,
        conflictFile: String? = nil,
        selectedNSFileVersion: CloudVersionDescriptor? = nil
    ) async -> (report: SyncConflictResolveReport?, errorMessage: String?) {
        guard let lib = libHandle, !libraryPath.isEmpty else {
            return (nil, TroveL10n.t("libio.s2.err.no_library_open", fallback: "未打开资源库"))
        }
        let libURL = URL(fileURLWithPath: libraryPath, isDirectory: true).standardizedFileURL
        let provider = cloudProvider
        let kindSnap = libraryKind
        let jdir = journalDir
        let wq = writeQueue

        appendCloudSyncLog(
            TroveL10n.f("libio.s2.log.conflict_resolve_start", fallback: "开始执行冲突恢复（策略：%@）…", strategy),
            level: "info",
            category: "conflict"
        )

        struct UnifiedResolveOutcome: Sendable {
            let report: SyncConflictResolveReport?
            let errorMessage: String?
            let remainingVersions: [CloudVersionDescriptor]
        }

        let outcome: UnifiedResolveOutcome = await Task.detached(priority: .userInitiated) {
            defer { Self.cleanupConflictStageDirectory() }
            Self.cleanupConflictStageDirectory()

            var stagedPaths: [String] = []
            var catalogVersions: [CloudVersionDescriptor] = []
            var packageVersions: [CloudVersionDescriptor] = []
            var nsfvVersions: [CloudVersionDescriptor] = []
            var stagedByVersionId: [String: String] = [:]
            var versionByStagedPath: [String: CloudVersionDescriptor] = [:]
            var versionByStagedName: [String: CloudVersionDescriptor] = [:]

            let catalogURL = libURL.appendingPathComponent("catalog.sqlite")
            let isManagedCloud = (kindSnap == .troveManaged && provider.isUbiquitousPath(libURL))
            if isManagedCloud {
                let collected = Self.collectUnresolvedNSFileVersions(
                    libURL: libURL,
                    catalogURL: catalogURL,
                    provider: provider
                )
                catalogVersions = collected.catalog
                packageVersions = collected.package
                nsfvVersions = collected.combined

                let stageDir = TrovePaths.conflictStageDir()
                for (idx, ver) in catalogVersions.enumerated() {
                    let dst = stageDir.appendingPathComponent(
                        Self.stagedConflictFileName(index: idx, version: ver, isPackage: false)
                    )
                    if let path = Self.stageNSFileVersionForSQLite(ver, to: dst, provider: provider) {
                        stagedPaths.append(path)
                        stagedByVersionId[ver.id] = path
                        versionByStagedPath[path] = ver
                        versionByStagedName[dst.lastPathComponent] = ver
                    }
                }
                for (idx, ver) in packageVersions.enumerated() {
                    let dst = stageDir.appendingPathComponent(
                        Self.stagedConflictFileName(index: idx, version: ver, isPackage: true)
                    )
                    if let path = Self.stageNSFileVersionForSQLite(ver, to: dst, provider: provider) {
                        stagedPaths.append(path)
                        stagedByVersionId[ver.id] = path
                        versionByStagedPath[path] = ver
                        versionByStagedName[dst.lastPathComponent] = ver
                    }
                }
            }

            let stratLow = strategy.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let chosenNSFV: CloudVersionDescriptor? = {
                if let explicit = selectedNSFileVersion {
                    return nsfvVersions.first(where: { $0.id == explicit.id }) ?? explicit
                }
                if let cf = conflictFile, !cf.isEmpty {
                    if let byPath = versionByStagedPath[cf] {
                        return byPath
                    }
                    let name = URL(fileURLWithPath: cf).lastPathComponent
                    if let byName = versionByStagedName[name] {
                        return byName
                    }
                    return nil
                }
                if stratLow == "keep_conflict", stagedPaths.isEmpty, nsfvVersions.count == 1 {
                    return nsfvVersions.first
                }
                return nil
            }()

            let effectiveConflictFile: String? = {
                if let cf = conflictFile, !cf.isEmpty {
                    let cfName = URL(fileURLWithPath: cf).lastPathComponent
                    if let matched = versionByStagedName[cfName], let freshPath = stagedByVersionId[matched.id] {
                        return freshPath
                    }
                    return cf
                }
                if let chosen = chosenNSFV, let staged = stagedByVersionId[chosen.id] {
                    return staged
                }
                return nil
            }()

            let res: (report: SyncConflictResolveReport?, errorMessage: String?) = await withCheckedContinuation { cont in
                wq.async {
                    let out = lib.resolveSyncConflicts(
                        strategy: strategy,
                        conflictFile: effectiveConflictFile,
                        extraConflictPaths: stagedPaths,
                        journalDir: jdir
                    )
                    cont.resume(returning: out)
                }
            }

            var nsfvErrorMessage: String? = nil
            if res.report != nil {
                let keepCatalogURL: URL? = {
                    guard !catalogVersions.isEmpty,
                          stratLow == "keep_conflict",
                          let chosen = chosenNSFV,
                          URL(fileURLWithPath: chosen.targetPath).standardizedFileURL == catalogURL.standardizedFileURL
                    else { return nil }
                    var isDir: ObjCBool = false
                    let exists = FileManager.default.fileExists(atPath: chosen.fileURL.path, isDirectory: &isDir)
                    return (exists && !isDir.boolValue) ? chosen.fileURL : nil
                }()

                let keepPackageURL: URL? = {
                    guard !packageVersions.isEmpty,
                          stratLow == "keep_conflict",
                          let chosen = chosenNSFV,
                          URL(fileURLWithPath: chosen.targetPath).standardizedFileURL == libURL.standardizedFileURL
                    else { return nil }
                    var isDir: ObjCBool = false
                    let exists = FileManager.default.fileExists(atPath: chosen.fileURL.path, isDirectory: &isDir)
                    // Only pass `keepURL` when replacing a package directory with a package directory.
                    return (exists && isDir.boolValue) ? chosen.fileURL : nil
                }()

                let hasNSFVWork = !catalogVersions.isEmpty || !packageVersions.isEmpty
                nsfvErrorMessage = await withCheckedContinuation { (cont: CheckedContinuation<String?, Never>) in
                    wq.async {
                        var errMsg: String? = nil
                        if hasNSFVWork {
                            // Suspend open SQLite fd BEFORE NSFileVersion replaces catalog.sqlite or package dir,
                            // then always resume and reload cleanly so Rust never writes to a stale unlinked inode.
                            let didSuspend = (lib.syncSuspendStore()?.ok == true)
                            defer {
                                if didSuspend {
                                    _ = lib.syncResumeStore()
                                }
                                _ = lib.reload()
                            }
                            if !catalogVersions.isEmpty {
                                do {
                                    try provider.markConflictVersionsResolved(at: catalogURL, keepURL: keepCatalogURL)
                                } catch {
                                    errMsg = TroveL10n.f("libio.s2.err.replace_conflict_db_failed", fallback: "替换冲突数据库版本失败：%@", error.localizedDescription)
                                }
                            }
                            if errMsg == nil, !packageVersions.isEmpty {
                                do {
                                    try provider.markConflictVersionsResolved(at: libURL, keepURL: keepPackageURL)
                                } catch {
                                    errMsg = TroveL10n.f("libio.s2.err.replace_conflict_pkg_failed", fallback: "替换冲突资源库包版本失败：%@", error.localizedDescription)
                                }
                            }
                        } else {
                            _ = lib.reload()
                        }
                        cont.resume(returning: errMsg)
                    }
                }
            }

            let remainingVersions: [CloudVersionDescriptor] = isManagedCloud
                ? Self.collectUnresolvedNSFileVersions(libURL: libURL, catalogURL: catalogURL, provider: provider).combined
                : []
            return UnifiedResolveOutcome(
                report: nsfvErrorMessage == nil ? res.report : nil,
                errorMessage: res.errorMessage ?? nsfvErrorMessage,
                remainingVersions: remainingVersions
            )
        }.value

        if let rep = outcome.report {
            cloudConflictVersions = outcome.remainingVersions
            hasSyncConflict = !rep.remainingConflicts.isEmpty || !outcome.remainingVersions.isEmpty
            syncConflictFiles = rep.remainingConflicts
            if libraryKind != .eagleLegacy {
                extendedMeta.reloadFromSQLite()
            }
            faceEngine.syncPeopleMapToLibrary(lib)
            refreshSummary()
            mediaPipeline?.rebindItemIndices(lib: lib)
            runQueryAndLayout()
            loadPrimaryInspector()
            refreshWritableStatus(silent: true)
            refreshCloudStatus(silent: true)
            appendCloudSyncLog(
                TroveL10n.f(
                    "libio.s2.log.conflict_resolve_done",
                    fallback: "冲突恢复完成（策略 %@，合并新增 %lld / 更新 %lld，归档 %lld 文件，剩余冲突 %lld）",
                    rep.strategy,
                    rep.mergedInserted,
                    rep.mergedUpdated,
                    rep.archivedFiles.count,
                    rep.remainingConflicts.count + outcome.remainingVersions.count
                ),
                level: "info",
                category: "conflict"
            )
            if rep.remainingConflicts.isEmpty && outcome.remainingVersions.isEmpty && isWritable {
                showToast(TroveL10n.t("libio.s2.toast.conflict_resolved_backup", fallback: "同步冲突已恢复，备份已保存在库外安全目录"))
            } else {
                showToast(
                    TroveL10n.t("libio.s2.toast.conflict_resolved_still_ro", fallback: "冲突处理已执行，当前仍处于只读状态，请查看剩余冲突或只读提示"),
                    severity: .warning
                )
            }
        } else if let err = outcome.errorMessage {
            appendCloudSyncLog(
                TroveL10n.f("libio.s2.log.conflict_resolve_failed", fallback: "冲突恢复失败：%@", err),
                level: "error",
                category: "conflict"
            )
            showToast(err, severity: .warning)
        }
        return (outcome.report, outcome.errorMessage)
    }

    private static let syncDiagISOFormatter = ISO8601DateFormatter()

    @discardableResult
    func exportSyncDiagnostics() -> URL? {
        let diagDir = TrovePaths.logsDir()
        let nowStr = Self.syncDiagISOFormatter.string(from: Date())
        let stamp = nowStr.replacingOccurrences(of: ":", with: "-")
        let outURL = diagDir.appendingPathComponent("icloud_sync_diagnostics_\(stamp).json")

        let ent = ICloudEntitlements.current
        let payload: [String: Any] = [
            "exportedAt": nowStr,
            "libraryPath": libraryPath,
            "libraryKind": libraryKind.rawValue,
            "isICloudLibrary": isICloudLibrary,
            "cloudProviderName": cloudProviderName,
            "syncSafeMode": syncSafeMode,
            "isWritable": isWritable,
            "readOnlyReason": readOnlyReasonMessage,
            "hasSyncConflict": hasSyncConflict,
            "syncConflictFiles": syncConflictFiles,
            "nsFileVersionConflictCount": cloudConflictVersions.count,
            "cloudSyncState": cloudSyncState.label,
            "cloudOnlyCount": cloudOnlyCount,
            "localItemCount": cloudStorageSummary.localItemCount,
            "localBytes": cloudStorageSummary.localBytes,
            "cloudOnlyBytes": cloudStorageSummary.cloudOnlyBytes,
            "lightweightPreviewBytes": cloudStorageSummary.lightweightPreviewBytes,
            "entitlementsTier": ent.activeTierSummary,
            "hasCloudDocumentsEntitlement": ent.hasCloudDocuments,
            "hasKeyValueStoreEntitlement": ent.hasKeyValueStore,
            "hasCloudKitEntitlement": ent.hasCloudKit,
            "hasEmbeddedProvisioningProfile": ent.hasEmbeddedProvisioningProfile,
            "deviceId": cloudSoftLease.deviceId,
            "hostName": cloudSoftLease.hostName,
            "lastWriterHostName": lastWriterHostName ?? "",
            "lastWriterTimestampMs": lastWriterTimestampMs ?? 0,
            "recentLogs": cloudSyncLogs.suffix(50).map { entry in
                [
                    "timestamp": Self.syncDiagISOFormatter.string(from: entry.timestamp),
                    "level": entry.level,
                    "category": entry.category,
                    "message": entry.message,
                ]
            },
        ]

        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]) else {
            showToast(TroveL10n.t("libio.s2.toast.diag_build_failed", fallback: "生成同步诊断包失败"), severity: .warning)
            return nil
        }
        do {
            try data.write(to: outURL, options: .atomic)
            NSWorkspace.shared.activateFileViewerSelecting([outURL])
            appendCloudSyncLog(
                TroveL10n.f("libio.s2.log.diag_exported", fallback: "已导出 iCloud 同步诊断报告：%@", outURL.lastPathComponent),
                level: "info",
                category: "diag"
            )
            showToast(TroveL10n.t("libio.s2.toast.diag_exported", fallback: "已导出同步诊断报告并在访达中显示"))
            return outURL
        } catch {
            showToast(
                TroveL10n.f("libio.s2.toast.diag_write_failed", fallback: "写入诊断报告失败：%@", error.localizedDescription),
                severity: .warning
            )
            return nil
        }
    }
}
