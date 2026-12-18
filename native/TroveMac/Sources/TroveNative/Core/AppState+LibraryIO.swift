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
            let detected = self.cloudProvider.detectProvider(for: URL(fileURLWithPath: path))
            if detected.kind.isFileProvider {
                return detected.displayName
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
            && !self.cloudProvider.isCloudManagedPath(URL(fileURLWithPath: updated.path))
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
        let wasPreviousSoftLease = supportsCloudSoftLease
        let wq = writeQueue
        let provider = cloudProvider
        let leaseMgr = cloudSoftLease
        openGeneration &+= 1
        let gen = openGeneration

        cloudStatusRefreshTask?.cancel()
        cloudStatusRefreshTask = nil
        openLibraryHydrationTask?.cancel()
        openLibraryHydrationTask = nil
        cloudHydration.cancelAll(provider: provider)
        WorkspaceWindowManager.shared.unregisterCloudPresenter(for: self)

        let openTaskId = "lib.open.\(String(windowSessionId.uuidString.prefix(8)))"
        let openingDisplayName = URL(fileURLWithPath: path).lastPathComponent
        canvasError = nil
        isLoadingLibrary = true
        TroveBackgroundScheduler.shared.registerTask(
            id: openTaskId,
            kind: .libraryOpen,
            title: TroveL10n.t("task.library_open", fallback: "正在打开与索引资源库"),
            detail: openingDisplayName,
            total: 0,
            canCancel: false
        )
        showQuickJump = false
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

        openLibraryHydrationTask = Task.detached(priority: .userInitiated) {
            // Drain pending writes, WAL-checkpoint, and release soft cloud lease for previous library.
            if let previousLib, previousKind != .eagleLegacy {
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    wq.async {
                        _ = previousLib.checkpoint(truncate: true)
                        cont.resume()
                    }
                }
            }
            if !previousPath.isEmpty && wasPreviousSoftLease {
                leaseMgr.release(libraryURL: URL(fileURLWithPath: previousPath))
            }

            if Task.isCancelled {
                await MainActor.run { [weak self] in
                    if let self, self.openGeneration == gen {
                        self.openLibraryHydrationTask = nil
                        self.isLoadingLibrary = false
                        self.isHydratingLibraryIndex = false
                        TroveBackgroundScheduler.shared.finishTask(id: openTaskId)
                    }
                    onOpened?(false)
                }
                return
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
                    while !Task.isCancelled && Date() < deadline {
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
                        if Task.isCancelled {
                            break
                        }
                    }
                    await MainActor.run { [weak self] in
                        guard let self, self.openGeneration == gen else { return }
                        self.isHydratingLibraryIndex = false
                    }
                    if Task.isCancelled {
                        await MainActor.run { [weak self] in
                            if let self, self.openGeneration == gen {
                                self.openLibraryHydrationTask = nil
                                self.isLoadingLibrary = false
                                TroveBackgroundScheduler.shared.finishTask(id: openTaskId)
                            }
                            onOpened?(false)
                        }
                        return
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
                self.openLibraryHydrationTask = nil
                self.isLoadingLibrary = false
                self.isHydratingLibraryIndex = false
                TroveBackgroundScheduler.shared.finishTask(id: openTaskId)
                guard let handle else {
                    let baseName = URL(fileURLWithPath: path).lastPathComponent
                    let errMessage: String
                    if let detail = capturedErr?.displayText, !detail.isEmpty {
                        errMessage = detail
                        self.showToast(
                            TroveL10n.f("libio.s2.toast.open_failed_detail", fallback: "打开资源库失败（%@）：%@", baseName, detail),
                            severity: .error
                        )
                    } else {
                        errMessage = TroveL10n.f("libio.s2.toast.open_failed", fallback: "打开资源库失败：%@", baseName)
                        self.showToast(errMessage, severity: .error)
                    }
                    TroveDiagnostics.shared.log(
                        "Failed to open library '\(baseName)': \(errMessage)",
                        level: .error,
                        category: .library
                    )
                    self.canvasError = LibraryCanvasError(
                        kind: .openLibraryFailed,
                        libraryPath: path,
                        libraryName: baseName,
                        message: errMessage
                    )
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
        self.canvasError = nil
        self.renameTargetItemIdx = nil
        self.renameItemAlsoRenameDiskFile = false
        rememberCurrentWorkspace()
        initialBakeTask?.cancel()
        initialBakeTask = nil
        privacyVault.removeVaultStateListener(id: windowSessionId)
        cancelPendingSearch()
        self.libHandle = handle
        self.libraryPath = path
        self.scheduleToneIndexBackfill(for: handle)
        self.canUndo = false
        self.canRedo = false
        self.undoLabel = ""
        self.redoLabel = ""
        self.scope = .all
        self.navigation = NavigationHistory()
        self.lastQueryContextSignature = nil
        self.pendingPostRemovalSelectionPos = nil
        self.pendingPostRemovalLightboxPos = nil
        self.lastRepeatableQuickAction = nil
        self.updateNavFlags()
        // Release previous library's session-activated fonts so external drives can eject cleanly,
        // and reset all Workspace Lens states/filters/references back to the fresh library scope.
        _ = FontActivationService.shared.unregisterAllOnTerminate()
        self.lensState.lutReferenceItemId = nil
        self.lensState.applyScopeChange(.all, fallbackLayoutMode: self.layoutMode)
        self.fontLensState.resetFilters()
        self.videoLensState.resetFilters(notify: false)
        self.lutLensState.releaseAll()
        self.lutLensState.resetToBuiltInChart()
        self.lutLensState.intensity = 1.0
        self.clearPreservedLibrarySelection()
        self.inboxCount = 0
        self.filters.clear()
        self.searchText = ""
        self.searchMode = .keyword
        self.semanticNegativeQuery = ""
        self.semanticExcludedIds.removeAll()
        self.isSemanticExcluding = false
        self.searchDSL.isSemanticExclusionTruncated = false
        self.semanticExclusionLatencyMs = 0
        self.semanticExclusionStatusMessage = nil
        self.searchDSL.semanticExclusionCacheKey = ""
        self.semanticReferenceItemIdx = nil
        self.semanticScoreById.removeAll()
        self.visualRecipe.clear()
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
        self.cloudStorageKind = .local
        self.cloudCapabilities = []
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
        // This window performs its first query after binding. Other windows still receive the lock event.
        let vaultKey = extendedMeta.currentLibraryKey
        privacyVault.reloadVaultFolders(lib: handle, libraryKey: vaultKey)
        privacyVault.addVaultStateListener(id: windowSessionId, libraryKey: vaultKey) { [weak self] in
            self?.handlePrivacyVaultStateChanged()
        }
        VideoWatchTracker.shared.reloadStats(lib: handle)
        if resolvedKind == .eagleLegacy && !self.extendedMeta.ocrCache.isEmpty {
            _ = handle.setOCRMap(self.extendedMeta.ocrCache)
        }
        self.vision.loadForLibrary(visionDir: self.extendedMeta.visionDirectoryURL)
        self.semanticEngine.loadForLibrary(libURL, packId: self.aiModels.activeSemanticPackId)
        self.faceEngine.loadForLibrary(libURL, appState: self)
        self.backgroundAIQueue.resetForLibraryChange()
        self.libraryOps.resetLibraryScopedState()
        self.duplicateController.resetForLibraryChange()
        self.filterScent.reset()
        self.warburgResonance.reset()
        self.sheetRouter.showVisualTrailsDrawer = false
        SmartCullingEngine.shared.ensureLoaded(for: path)
        LocalVLMHub.shared.ensureLoaded(for: path)

        // Single-FSEvents invariant: explicitly disable `LibraryWatcher.swift` for `.inPlaceFolder`
        // (and `.troveManaged`); Rust `trove-ingest::watch` drives the sole FSEventStream for In-Place.
        self.libraryWatcher?.stop()
        self.libraryWatcher = nil
        if resolvedKind == .eagleLegacy {
            let watcher = LibraryWatcher(
                libraryURL: libURL,
                selfWriteTimestampMsProvider: { [weak handle] in
                    handle?.lastSelfWriteMs ?? 0
                }
            ) { [weak self] in
                DispatchQueue.main.async {
                    self?.reloadLibrary()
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
        self.syncNetworkVolumeLifecycleOnLibraryChange(path: path, summary: summary)
        if self.shouldPersistUserPreferences {
            let resolvedCloudProvider: String? = {
                if self.isApplePhotosLibrary { return "iCloud Photos" }
                let detected = self.cloudProvider.detectProvider(for: libURL)
                if detected.kind.isFileProvider {
                    return detected.displayName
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

        self.ingestManager.bindLibrary(handle, libraryPath: path)
        WorkspaceWindowManager.shared.noteLibraryDidOpen(in: self)
        Task.detached(priority: .background) {
            TrovePaths.cleanupStaleClipboardStaging()
        }
        self.wallView?.resetForLibraryChange()
        self.listView?.resetForLibraryChange()
        self.mediaPipeline?.enableHDRDecode = (self.displayOptions.hdrDisplayMode != .sdrReference)
        // File Provider lifecycle wiring (iCloud Drive + ~/Library/CloudStorage/*):
        // detect provider & capabilities, acquire soft multi-device lease,
        // auto-enforce Sync-Safe when configured, and register shared NSFilePresenter.
        let detectedCloud = self.cloudProvider.detectProvider(for: libURL)
        if self.isApplePhotosLibrary {
            self.cloudStorageKind = .iCloudPhotos
            self.cloudCapabilities = .iCloudPhotosDefaults
            self.isICloudLibrary = true
            self.cloudProviderName = "iCloud Photos"
            self.applePhotosAuthState = ApplePhotosBridge.shared.currentAuthState(forceRefresh: true)
        } else if detectedCloud.kind.isFileProvider {
            self.cloudStorageKind = detectedCloud.kind
            self.cloudCapabilities = detectedCloud.capabilities
            self.isCloudSyncedPath = true
            self.isICloudLibrary = (detectedCloud.kind == .iCloudDrive)
            if detectedCloud.kind != .genericFileProvider || self.cloudProviderName == "Local" || self.cloudProviderName.isEmpty {
                self.cloudProviderName = detectedCloud.displayName
            }
        } else if self.cloudProviderName.lowercased().contains("icloud") {
            self.cloudStorageKind = .iCloudDrive
            self.cloudCapabilities = .iCloudDriveDefaults
            self.isICloudLibrary = true
            self.isCloudSyncedPath = true
        }
        self.mediaPipeline?.syncLightweightPreviews = (self.supportsCloudLightweightPreviews && self.cloudSyncPolicy.syncLightweightPreviews)
        self.mediaPipeline?.bindLibrary(handle, libPath: path, summary: summary)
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

        if self.supportsCloudSoftLease {
            if let peer = self.cloudSoftLease.acquireOnOpen(libraryURL: libURL) {
                self.cloudSoftLeasePeer = peer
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
            if self.supportsCloudFilePresenter {
                WorkspaceWindowManager.shared.registerCloudPresenter(for: self, libraryURL: libURL)
            } else {
                WorkspaceWindowManager.shared.unregisterCloudPresenter(for: self)
            }
            if self.cloudSyncPolicy.autoSyncSafeOnICloud
                && self.cloudCapabilities.contains(.autoSyncSafe)
                && !self.syncSafeMode
                && self.isWritable
            {
                self.setSyncSafeMode(true)
            }
        } else if self.isApplePhotosLibrary {
            self.cloudSyncState = self.applePhotosAuthState.canReadLibrary
                ? .idleSynced
                : .offlineOrPaused(
                    TroveL10n.t("apple_photos.sync.auth_required", fallback: "需要「照片」访问权限")
                )
        } else if self.isFileProviderCloudLibrary || self.isICloudLibrary {
            self.cloudSyncState = self.hasSyncConflict ? .conflicted(max(1, self.syncConflictFiles.count)) : .idleSynced
        } else {
            WorkspaceWindowManager.shared.unregisterCloudPresenter(for: self)
            self.cloudSyncState = .local
        }
        self.refreshCloudStatus(silent: true)
        VisualTrailsStore.shared.reload(for: self, force: true)
        self.agentProposals.bind(to: self)
        bindWorkspace(to: extendedMeta.currentLibraryKey)

        navigation.capture(currentNavigationEntry(captureAnchor: false))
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

        self.showToast(
            TroveL10n.f("libio.s2.toast.loaded_items_clean", fallback: "已打开「%@」· %lld 项", self.libraryName, handle.itemCount)
        )
    }

    func reloadLibrary() {
        guard let lib = libHandle else { return }
        if libraryKind == .inPlaceFolder && !isInPlaceOfflineReadOnly {
            triggerInPlaceRescan()
            return
        }
        reloadLibraryProjection(lib)
    }

    func reloadLibraryProjection(_ lib: TroveLibraryHandle) {
        let pathSnap = libraryPath
        let reloadTaskId = "lib.open.\(String(windowSessionId.uuidString.prefix(8)))"
        canvasError = nil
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
            let reloadErr = ok ? nil : TroveLibraryHandle.lastError()
            let sum = ok ? lib.summaryDict() : nil
            await MainActor.run { [weak self] in
                guard let self, self.libHandle === lib else { return }
                self.isLoadingLibrary = false
                TroveBackgroundScheduler.shared.finishTask(id: reloadTaskId)
                if ok {
                    self.canvasError = nil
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
                    let detail = (reloadErr?.displayText).flatMap { $0.isEmpty ? nil : $0 }
                        ?? TroveL10n.t("libio.s2.toast.reload_failed", fallback: "刷新索引失败")
                    TroveDiagnostics.shared.log(
                        "Failed to reload library '\(self.libraryName)': \(detail)",
                        level: .error,
                        category: .library
                    )
                    self.canvasError = LibraryCanvasError(
                        kind: .reloadLibraryFailed,
                        libraryPath: pathSnap,
                        libraryName: self.libraryName,
                        message: detail
                    )
                    self.showToast(TroveL10n.t("libio.s2.toast.reload_failed", fallback: "刷新索引失败"), severity: .error)
                }
            }
        }
    }

    func retryCanvasError() {
        guard let err = canvasError else { return }
        switch err.kind {
        case .openLibraryFailed:
            if !err.libraryPath.isEmpty {
                openLibrary(path: err.libraryPath)
            } else {
                canvasError = nil
                openLibraryManager()
            }
        case .reloadLibraryFailed:
            if libHandle != nil {
                reloadLibrary()
            } else if !err.libraryPath.isEmpty {
                openLibrary(path: err.libraryPath)
            } else {
                canvasError = nil
            }
        }
    }

    func dismissCanvasError() {
        canvasError = nil
    }

    func refreshSummary() {
        guard let lib = libHandle, let sum = lib.summaryDict() else { return }
        applySummaryDict(sum, fallbackPath: libraryPath, itemCount: lib.itemCount)
    }

    @discardableResult
    func guardWritableForLibraryMutation() -> Bool {
        guard let reason = activeReadOnlyReason else { return true }
        switch reason {
        case .syncConflict:
            showToast(
                reason.localizedMessage,
                severity: .warning,
                viewActionTitle: TroveL10n.t("libio.s2.action.resolve_sync_conflict", fallback: "处理同步冲突")
            ) { [weak self] in self?.activeBatchSheet = .syncConflict }
        case .icloudSoftLease:
            showToast(
                reason.localizedMessage,
                severity: .warning,
                viewActionTitle: TroveL10n.t("libio.s2.action.sync_settings", fallback: "同步设置")
            ) { [weak self] in self?.openSettings(tab: .sync) }
        default:
            showToast(reason.localizedMessage, severity: .warning)
        }
        return false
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
                    next.storageWritable = FFIJSON.bool(sum, "writable") ?? !next.isInPlaceOfflineReadOnly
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
            next.cloudStorageKind = .iCloudPhotos
            next.cloudCapabilities = .iCloudPhotosDefaults
            next.cloudProviderName = "iCloud Photos"
            next.isICloudLibrary = true
        } else {
            let detected = !fallbackPath.isEmpty
                ? cloudProvider.detectProvider(for: URL(fileURLWithPath: fallbackPath))
                : (kind: CloudStorageProviderKind.local, displayName: "Local", capabilities: CloudProviderCapabilities())
            let rawCloudProv = FFIJSON.nonEmptyStr(sum, "cloudProvider", "cloud_provider")
            if detected.kind.isFileProvider {
                next.cloudStorageKind = detected.kind
                next.cloudCapabilities = detected.capabilities
                next.isCloudSyncedPath = true
                next.isICloudLibrary = (detected.kind == .iCloudDrive)
                if detected.kind == .genericFileProvider, let rawCloudProv, rawCloudProv.lowercased() != "local" {
                    next.cloudProviderName = rawCloudProv
                } else {
                    next.cloudProviderName = detected.displayName
                }
            } else if let rawCloudProv, rawCloudProv.lowercased() != "local" {
                next.cloudProviderName = rawCloudProv
                if rawCloudProv.lowercased().contains("icloud") {
                    next.cloudStorageKind = .iCloudDrive
                    next.cloudCapabilities = .iCloudDriveDefaults
                    next.isICloudLibrary = true
                } else {
                    next.cloudStorageKind = .local
                    next.cloudCapabilities = []
                    next.isICloudLibrary = false
                }
            } else {
                next.cloudStorageKind = .local
                next.cloudCapabilities = []
                next.isICloudLibrary = false
            }
        }
        if let host = FFIJSON.nonEmptyStr(sum, "lastWriterHost", "last_writer_host") {
            next.lastWriterHostName = host
        }
        if let ts = FFIJSON.int64(sum, "lastWriterTsMs", "last_writer_ts_ms") {
            next.lastWriterTimestampMs = ts
        }
        next.xmpMode = XmpSidecarMode.fromWireString(FFIJSON.str(sum, "xmpMode", "xmp_mode"))
        next.storageWritable = FFIJSON.bool(sum, "writable") ?? !next.isInPlaceOfflineReadOnly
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
        initialBakeTask?.cancel()
        guard let pipeline = mediaPipeline, let store = pipeline.l0Store else { return }
        let path = libraryPath
        let managed = libraryKind == .troveManaged
        // Only the first screen needs eager page-in. Background work follows the library in small
        // batches so it never pins a previous layout or a copy of the entire ID index during edits.
        let viewport = layout?.withRectsV4 { rects in
            rects.prefix(64).filter { $0.has_thumb != 0 }.map(\.item_idx)
        } ?? []
        initialBakeTask = Task.detached(priority: .utility) {
            let total = lib.itemCount
            let visible = Set(viewport)
            func candidate(_ idx: UInt32, id: String, priority: Float) -> L0AstcAtlasStore.BakeCandidate? {
                let mtime = lib.itemMediaInfo(itemIdx: idx)?.mtimeNs ?? 1
                if priority >= 2, store.lookup(itemId: id)?.mtimeNs == mtime { return nil }

                // A cold bake must never hydrate a cloud placeholder.
                func localPath(_ value: String?) -> String {
                    guard let value, !value.isEmpty, !ICloudPlatformService.isDataless(path: value) else { return "" }
                    return value
                }
                let thumbPath = lib.thumbPath(itemIdx: idx)
                let origPath = lib.originalPath(itemIdx: idx)
                var thumb = localPath(thumbPath)
                let original = thumbPath == origPath ? "" : localPath(origPath)
                if managed && thumb.isEmpty && original.isEmpty {
                    thumb = ICloudPlatformService.existingLightweightPreviewPath(libraryPath: path, itemId: id) ?? ""
                }
                guard !thumb.isEmpty || !original.isEmpty else { return nil }
                return .init(itemId: id, thumbPath: thumb, origPath: original, mtimeNs: mtime, priority: priority)
            }

            // Never carry the library index across a suspension. Resolve paths against one revision.
            func enqueue(_ indices: [UInt32], eager: Bool) {
                while !Task.isCancelled {
                    let revision = lib.rev
                    // Copy only this batch before probing paths. Holding the full array during I/O
                    // would make a concurrent edit copy all of the library's ID slots.
                    let ids = pipeline.itemMapping(for: lib, revision: revision).map { mapping in
                        indices.map { i in Int(i) < mapping.ids.count ? mapping.ids[Int(i)] : nil }
                    }
                    var batch: [L0AstcAtlasStore.BakeCandidate] = []
                    for (order, idx) in indices.enumerated() {
                        if Task.isCancelled { return }
                        guard let id = ids?[order] ?? lib.itemId(itemIdx: idx), !id.isEmpty else { continue }
                        let priority = eager ? Float(order) * 0.01 : 2 + Float(idx) * 0.001
                        if let item = candidate(idx, id: id, priority: priority) { batch.append(item) }
                    }
                    if lib.rev != revision { continue }
                    if !Task.isCancelled { store.scheduleStreamingBake(candidates: batch) }
                    return
                }
            }

            enqueue(viewport, eager: true)
            let step = L0AstcAtlasStore.initialBakeBatchSize
            for start in stride(from: 0, to: total, by: step) {
                await store.waitForBakeCapacity()
                if Task.isCancelled { return }
                let range = UInt32(start)..<UInt32(min(start + step, total))
                enqueue(range.filter { !visible.contains($0) }, eager: false)
            }
        }
    }
}
