import Foundation

/// One-time idempotent migrator that moves all pre-1.0 versioned `UserDefaults` keys
/// (`trove.v07.*`, `trove.v08.*`, `trove.v085.*`, `trove.v09.*`, `trove.v095.*`) into the
/// stable v1.0 `trove.<domain>.<name>` namespace without data loss.
///
/// Must run once at process launch before any `@AppStorage`, `AppState`, or singleton reads defaults.
enum LegacyDefaultsMigrator {
    static let migrationVersionDefaultsKey = "trove.defaults.migrationVersion"
    static let currentMigrationVersion = 1

    /// Legacy `NSUbiquitousKeyValueStore` key preserved as read-only fallback for cross-device upgrades.
    static let legacyPortablePreferencesKVSKey = "trove.v08.portablePreferences"
    static let portablePreferencesKVSKey = "trove.icloud.portablePreferences"

    /// Exact `(legacyKey, canonicalKey)` mapping for all pre-1.0 static preference keys.
    static let exactKeyMappings: [(legacy: String, canonical: String)] = [
        // Updates (TroveUpdateChecker)
        ("trove.v08.lastUpdateCheckAt", "trove.update.lastCheckedAt"),
        ("trove.v095.updateAutoCheckEnabled", "trove.update.autoCheckEnabled"),
        ("trove.v095.updateCheckIntervalHours", "trove.update.checkIntervalHours"),
        ("trove.v095.updateSkippedVersion", "trove.update.skippedVersion"),

        // Bundled CLI (TroveCLIInstaller)
        ("trove.v095.cliInstallLocation", "trove.cli.installLocation"),

        // App & Lightbox preferences (AppState)
        ("trove.v08.lightboxStageBg", "trove.lightbox.stageBackground"),
        ("trove.v09.openAction.space", "trove.openAction.space"),
        ("trove.v09.openAction.enter", "trove.openAction.enter"),
        ("trove.v09.openAction.doubleClick", "trove.openAction.doubleClick"),
        ("trove.v08.keepMenuBarResident", "trove.app.keepMenuBarResident"),

        // Core services
        ("trove.v095.spotlightIndexingEnabled", "trove.spotlight.indexingEnabled"),
        ("trove.v095.externalEditAutoRevisionEnabled", "trove.externalEdit.autoRevisionEnabled"),
        ("trove.v08.icloudSyncPolicy", "trove.icloud.syncPolicy"),
        ("trove.v08.deviceId", "trove.icloud.deviceId"),
        ("trove.v085.vaultAutoLockMinutes", "trove.vault.autoLockMinutes"),
        ("trove.v08.languagePreference", "trove.l10n.languagePreference"),
        ("trove.v09.workspaceLensByScope", "trove.workspace.lensByScope"),
        ("trove.v07.canvasDisplayOptions", "trove.canvas.displayOptions"),
        ("trove.v095.detachedFollowSelection", "trove.window.detachedFollowSelection"),

        // Sheets, overlays & lenses
        ("trove.v08.batchRenamePresets", "trove.batchRename.presets"),
        ("trove.v08.exportCustomPresets", "trove.export.customPresets"),
        ("trove.v095.hasCompletedFirstRunOnboarding", "trove.onboarding.completed"),
        ("trove.v095.floatingMoodboard.edgeSnap", "trove.moodboard.floatingEdgeSnap"),
        ("trove.v095.floatingMoodboard.globalUnlockHotKey", "trove.moodboard.floatingGlobalUnlockHotKey"),
        ("trove.v09.fontLens.sampleText", "trove.fontLens.sampleText"),
        ("trove.v09.fontLens.pointSize", "trove.fontLens.pointSize"),
        ("trove.v09.fontLens.expandFamilies", "trove.fontLens.expandFamilies"),
        ("trove.v09.lutLens.intensity", "trove.lutLens.intensity"),
        ("trove.v09.lutLens.referenceByLib", "trove.lutLens.referenceByLib"),
        ("trove.v08.lightboxShowFilmstrip", "trove.lightbox.showFilmstrip"),
        ("trove.v07.lightboxAutoAdvance", "trove.lightbox.autoAdvance"),
        ("trove.v08.listHiddenColumns", "trove.list.hiddenColumns"),
        ("trove.v08.listColumnWidths", "trove.list.columnWidths"),
        ("trove.v08.listColumnOrder", "trove.list.columnOrder"),
        ("trove.v08.quickJumpMRU", "trove.quickJump.mru"),

        // Sidebar section expansion & pinned favorites
        ("trove.v08.sb.expLibrary", "trove.sidebar.expLibrary"),
        ("trove.v08.sb.expPinned", "trove.sidebar.expPinned"),
        ("trove.v08.sb.expOrganize", "trove.sidebar.expOrganize"),
        ("trove.v08.sb.expSmartFolders", "trove.sidebar.expSmartFolders"),
        ("trove.v08.sb.expPhysicalFolders", "trove.sidebar.expPhysicalFolders"),
        ("trove.v08.sb.expVirtualFolders", "trove.sidebar.expVirtualFolders"),
        ("trove.v08.sb.expFolders", "trove.sidebar.expFolders"),
        ("trove.v085.sb.expPrivateVault", "trove.sidebar.expPrivateVault"),
        ("trove.v09.sb.expDomains", "trove.sidebar.expDomains"),
        ("trove.v08.sb.expFormats", "trove.sidebar.expFormats"),
        ("trove.v08.sb.expTagGroups", "trove.sidebar.expTagGroups"),
        ("trove.v08.sb.expTags", "trove.sidebar.expTags"),
        ("trove.v09.sb.pinnedFoldersByLib", "trove.sidebar.pinnedFoldersByLib"),
        ("trove.v09.sb.pinnedTagsByLib", "trove.sidebar.pinnedTagsByLib"),
        ("trove.v08.sb.pinnedFolders", "trove.sidebar.legacyPinnedFolders"),
        ("trove.v08.sb.pinnedTags", "trove.sidebar.legacyPinnedTags"),

        // Video lens & Visual Radar
        ("trove.v09.videoLens.displayMode", "trove.videoLens.displayMode"),
        ("trove.v09.videoLens.hoverAudioEnabled", "trove.videoLens.hoverAudioEnabled"),
        ("trove.v095.visualRadarWeights", "trove.visualRadar.weights"),
    ]

    /// Dynamic per-library / per-folder prefix families migrated by scanning existing defaults keys.
    static let prefixKeyMappings: [(legacyPrefix: String, canonicalPrefix: String)] = [
        ("trove.v095.recentSearches.", "trove.search.recent."),
        ("trove.v095.workspacePresets.", "trove.workspace.presets."),
        ("trove.v08.sb.fexp.", "trove.sidebar.folderExpanded."),
    ]

    private static let runLock = NSLock()
    private static var hasMigratedStandard = false

    /// Runs the one-time migration on `userDefaults` (defaults to `.standard`).
    /// Never overwrites an existing value under the canonical key; preserves legacy keys intact
    /// as read-only safety backups so rollback never loses settings.
    @discardableResult
    static func migrateIfNeeded(
        userDefaults: UserDefaults = .standard,
        force: Bool = false
    ) -> Int {
        let isStandard = (userDefaults === UserDefaults.standard)
        if isStandard && !force {
            let alreadyDone = runLock.withLock { () -> Bool in
                if hasMigratedStandard { return true }
                return false
            }
            if alreadyDone { return 0 }
        }

        if !force, userDefaults.integer(forKey: migrationVersionDefaultsKey) >= currentMigrationVersion {
            if isStandard {
                runLock.withLock { hasMigratedStandard = true }
            }
            return 0
        }

        var migratedCount = 0

        for (legacy, canonical) in exactKeyMappings {
            if userDefaults.object(forKey: canonical) == nil,
               let existing = userDefaults.object(forKey: legacy)
            {
                userDefaults.set(existing, forKey: canonical)
                migratedCount += 1
            }
        }

        // Migrate dynamic prefixed keys (recent searches, workspace presets, folder expansion states).
        let allKeys = userDefaults.dictionaryRepresentation().keys
        for key in allKeys {
            for (legacyPrefix, canonicalPrefix) in prefixKeyMappings {
                if key.hasPrefix(legacyPrefix) {
                    let suffix = String(key.dropFirst(legacyPrefix.count))
                    guard !suffix.isEmpty else { continue }
                    let canonical = canonicalPrefix + suffix
                    if userDefaults.object(forKey: canonical) == nil,
                       let existing = userDefaults.object(forKey: key)
                    {
                        userDefaults.set(existing, forKey: canonical)
                        migratedCount += 1
                    }
                    break
                }
            }
        }

        userDefaults.set(currentMigrationVersion, forKey: migrationVersionDefaultsKey)
        if isStandard {
            runLock.withLock { hasMigratedStandard = true }
        }
        return migratedCount
    }
}
