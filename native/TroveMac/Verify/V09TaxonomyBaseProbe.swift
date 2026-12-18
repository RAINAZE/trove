#if TROVE_VERIFY
import AppKit
import CoreGraphics
import CryptoKit
import CTroveFFI
import Foundation
import ImageIO
import UniformTypeIdentifiers

// MARK: - Suite: v09_base (Phase 0 Orthogonal Taxonomy, Schema v3, Virtual/Compound, C-ABI #78 Slab, SVGSanitizer & MCP v3 NO_MCP)

@MainActor
func runV09TaxonomyBaseProbeSuite(tempRoot: URL) async -> [E2ECaseResult] {
    [
        await E2EProbeUtil.runCase(suite: "v09_base", name: "taxonomy_before_library_open") {
            let manifest = TroveLibraryHandle.taxonomyManifest()
            let entries = manifest?["extClassifications"] as? [[String: Any]] ?? []
            let aligned = !entries.isEmpty && entries.allSatisfy { entry in
                guard let ext = entry["ext"] as? String, let code = entry["code"] as? UInt16 else { return false }
                return AssetTaxonomy.lowercasedExt(forCode: code) == ext
                    && AssetTaxonomy.uppercasedExt(forCode: code) == ext.uppercased()
                    && AssetTaxonomy.domain(forExt: "." + ext.uppercased()).rawValue == FFIJSON.uint8(entry, "domain")
            }
            let routes = ["gif", "apng"].allSatisfy {
                AssetTaxonomy.domain(forExt: $0) == .motionVideo && AssetTaxonomy.imageExts.contains($0)
                    && !AssetTaxonomy.videoExts.contains($0)
            } && AssetTaxonomy.videoContainerExts.contains("mp4")
                && !AssetTaxonomy.videoContainerExts.contains("lottie")
                && AssetTaxonomy.model3dExts.contains("hdr")
                && Set(AppState.parseAutoRuleExtensions("raw")) == AssetTaxonomy.rawExts
            return ProbeCaseOutcome(passed: aligned && routes, detail: "aligned=\(aligned), routes=\(routes)",
                                    metrics: ["formats": entries.count])
        },
        await runV09SchemaV2ToV3HotBackupAndConflictReadOnly(tempRoot: tempRoot),
        await runV09VirtualCrudUndoRedoMaterializeAndInPlaceZeroPollution(tempRoot: tempRoot),
        await runV09LayoutBitfieldsAndCardMetaSlabPerf(tempRoot: tempRoot),
        await runV09SVGSanitizerAttackDefenseMatrix(tempRoot: tempRoot),
        await runV09McpV3ToolsNoMcpZeroLeakAndLinksIsolation(tempRoot: tempRoot),
    ]
}

// MARK: - Case 1: Schema v2 -> v3 Mandatory VACUUM INTO Hot Backup, Idempotent Migration & Sync-Conflict Read-Only

@MainActor
private func runV09SchemaV2ToV3HotBackupAndConflictReadOnly(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "v09_base", name: "v09_base_schema_v2_to_v3_hot_backup_and_conflict_readonly") {
        let caseDir = try E2EProbeUtil.makeTempDir("v09_schema_v2_v3", under: tempRoot)
        let cacheDir = try E2EProbeUtil.makeTempDir("cache", under: caseDir)
        let libURL = try E2EProbeUtil.makeTempManagedLib(under: caseDir, name: "LegacyV2Vault")
        let fm = FileManager.default
        let catalogURL = libURL.appendingPathComponent("catalog.sqlite")
        let manifestURL = libURL.appendingPathComponent("manifest.json")

        // Downgrade freshly created DB to authentic Schema v2 (user_version=2, no v3 tables/columns, legacy media_flags & audio_waveforms.bpm)
        var libraryId = "trv_v09_upgrade_test"
        if let mData = try? Data(contentsOf: manifestURL),
           var mObj = (try? JSONSerialization.jsonObject(with: mData)) as? [String: Any]
        {
            if let lid = mObj["library_id"] as? String, !lid.isEmpty { libraryId = lid }
            mObj["format_version"] = 2
            mObj.removeValue(forKey: "min_reader_schema")
            if let outData = try? JSONSerialization.data(withJSONObject: mObj, options: [.prettyPrinted, .sortedKeys]) {
                try? outData.write(to: manifestURL, options: .atomic)
            }
        }

        let downgradeSQL = """
        PRAGMA foreign_keys = OFF;
        DROP TRIGGER IF EXISTS trg_assets_delete_cleanup_workflow_kv;
        DROP INDEX IF EXISTS idx_assets_domain;
        DROP INDEX IF EXISTS idx_assets_repr;
        DROP TABLE IF EXISTS moodboard_edges;
        DROP TABLE IF EXISTS trail_steps;
        DROP TABLE IF EXISTS visual_trails;
        DROP TABLE IF EXISTS asset_refs;
        DROP TABLE IF EXISTS asset_preservation;
        DROP TABLE IF EXISTS sync_tombstones;
        DROP TABLE IF EXISTS asset_members;
        DROP TABLE IF EXISTS bundle_suppressions;
        DROP TABLE IF EXISTS asset_payloads;
        DROP TABLE IF EXISTS asset_domain_meta;
        DROP TABLE IF EXISTS asset_text_content;
        DROP TABLE IF EXISTS asset_links;
        ALTER TABLE assets DROP COLUMN domain;
        ALTER TABLE assets DROP COLUMN representation;
        ALTER TABLE assets DROP COLUMN subtype;
        ALTER TABLE assets DROP COLUMN card_grammar;
        ALTER TABLE assets DROP COLUMN traits;
        ALTER TABLE assets DROP COLUMN traits_ext;
        ALTER TABLE assets DROP COLUMN compound_kind;
        ALTER TABLE assets DROP COLUMN compound_count;
        ALTER TABLE assets DROP COLUMN bundle_policy;
        INSERT INTO assets(
            id, root_id, rel_path, name, ext, width, height, size_bytes,
            btime_ms, mtime_ms, file_mtime_ns, star, triage, is_deleted, is_missing,
            url, annotation, dominant_rgb, media_flags
        ) VALUES
            ('V2_RAW_01', 'managed', '00/V2_RAW_01__hero.raf', 'hero', 'raf', 6000, 4000, 24000000,
             1700000001000, 1700000001000, 1700000001000000000, 4, 0, 0, 0, '', 'v2 raw', 11223344, 8),
            ('V2_WAV_01', 'managed', '01/V2_WAV_01__loop.wav', 'loop', 'wav', 0, 0, 512000,
             1700000002000, 1700000002000, 1700000002000000000, 3, 0, 0, 0, '', 'v2 audio', 4455667, 0);
        INSERT INTO audio_waveforms(asset_id, peaks, sample_rate, bitrate_kbps, bpm, updated_at_ms)
        VALUES ('V2_WAV_01', X'1020304050607080', 44100, 1411, 128.0, 1700000002000);
        INSERT OR REPLACE INTO library_meta(key, value) VALUES ('schema_version', '2');
        PRAGMA wal_checkpoint(TRUNCATE);
        PRAGMA journal_mode = DELETE;
        PRAGMA user_version = 2;
        PRAGMA foreign_keys = ON;
        """

        let seededV2Ok = E2EProbeUtil.sqliteExec(dbPath: catalogURL.path, sql: downgradeSQL)
        let v2VersionBefore = E2EProbeUtil.sqliteScalarInt64(dbPath: catalogURL.path, sql: "PRAGMA user_version;")
        try E2EProbeUtil.expect(
            seededV2Ok && v2VersionBefore == 2,
            "failed preparing synthetic Schema v2 catalog (ok=\(seededV2Ok), ver=\(String(describing: v2VersionBefore)))"
        )

        let backupsDir = TrovePaths.stateRoot().appendingPathComponent("backups", isDirectory: true)
        let backupsBefore = Set((try? fm.contentsOfDirectory(atPath: backupsDir.path)) ?? [])

        // 1) Open v2 library -> triggers mandatory VACUUM INTO hot backup + v2->v3 transactional upgrade
        var openedCount = 0
        var reopenCount = 0
        do {
            let lib = try E2EProbeUtil.unwrap(
                TroveLibraryHandle(path: libURL.path, cacheDir: cacheDir.path),
                "failed opening v2 library for migration: \(TroveLibraryHandle.lastError()?.displayText ?? "unknown")"
            )
            openedCount = lib.itemCount
            _ = lib.checkpoint(truncate: true)
        }

        let backupsAfterFirst = Set((try? fm.contentsOfDirectory(atPath: backupsDir.path)) ?? [])
        let newBackups = backupsAfterFirst.subtracting(backupsBefore)
            .filter { ($0.contains("_v2_pre_v4_") || $0.contains("_v2_pre_v3_")) && $0.hasSuffix(".sqlite") }
        let backupFileName = newBackups.sorted().first
        var backupExistsAndValid = false
        var backupSizeBytes: Int64 = 0
        if let name = backupFileName {
            let bPath = backupsDir.appendingPathComponent(name).path
            backupSizeBytes = ((try? fm.attributesOfItem(atPath: bPath)[.size]) as? NSNumber)?.int64Value ?? 0
            let bVer = E2EProbeUtil.sqliteScalarInt64(dbPath: bPath, sql: "PRAGMA user_version;")
            let bIntegrityOk = E2EProbeUtil.sqliteIntegrityCheckOk(dbPath: bPath)
            backupExistsAndValid = backupSizeBytes > 4096 && bVer == 2 && bIntegrityOk
        }

        // Verify upgraded Schema v3 tables, backfilled traits/bpm, no FTS5 (<50k), and manifest format_version=3
        let v3VersionAfter = E2EProbeUtil.sqliteScalarInt64(dbPath: catalogURL.path, sql: "PRAGMA user_version;")
        let v3TablesCount = E2EProbeUtil.sqliteScalarInt64(
            dbPath: catalogURL.path,
            sql: """
            SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name IN (
                'asset_members','bundle_suppressions','asset_payloads',
                'asset_domain_meta','asset_text_content','asset_links','audio_waveforms'
            );
            """
        )
        let hasFtsTable = (E2EProbeUtil.sqliteScalarInt64(
            dbPath: catalogURL.path,
            sql: "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='fts_assets';"
        ) ?? 1) > 0
        let migratedRawTraits = E2EProbeUtil.sqliteScalarInt64(dbPath: catalogURL.path, sql: "SELECT traits FROM assets WHERE id='V2_RAW_01';")
        let migratedAudioBpm = E2EProbeUtil.sqliteScalarDouble(dbPath: catalogURL.path, sql: "SELECT audio_bpm FROM asset_domain_meta WHERE asset_id='V2_WAV_01';")

        var manifestFormatVerAfter = -1
        if let mData = try? Data(contentsOf: manifestURL),
           let mObj = (try? JSONSerialization.jsonObject(with: mData)) as? [String: Any]
        {
            manifestFormatVerAfter = (mObj["format_version"] as? NSNumber)?.intValue ?? -1
        }

        // 2) Reopen migrated v3 library -> verify idempotent (zero duplicate backups created)
        do {
            if let lib2 = TroveLibraryHandle(path: libURL.path, cacheDir: cacheDir.path) {
                reopenCount = lib2.itemCount
                _ = lib2.checkpoint(truncate: true)
            }
        }
        let backupsAfterReopen = Set((try? fm.contentsOfDirectory(atPath: backupsDir.path)) ?? [])
        let idempotentNoExtraBackup = backupsAfterReopen == backupsAfterFirst

        // 3) Sync-conflict read-only guard on user_version=3: switch to DELETE journal, snapshot SHA-256, plant conflict file, reopen -> zero writes!
        _ = E2EProbeUtil.sqliteExec(dbPath: catalogURL.path, sql: "PRAGMA wal_checkpoint(TRUNCATE); PRAGMA journal_mode = DELETE;")
        let dbBytesBeforeConflict = (try? Data(contentsOf: catalogURL)) ?? Data()
        let shaBeforeConflict = SHA256.hash(data: dbBytesBeforeConflict).map { String(format: "%02x", $0) }.joined()
        let conflictURL = libURL.appendingPathComponent("catalog.sqlite.sync-conflict-20261201")
        try? dbBytesBeforeConflict.write(to: conflictURL, options: .atomic)

        let conflictProbe = TroveLibraryHandle.probeLibrary(path: libURL.path, stateDir: TrovePaths.stateRoot().path)
        var conflictReadOnlyOk = false
        var conflictWriteBlocked = false
        do {
            if let cLib = TroveLibraryHandle(path: libURL.path, cacheDir: cacheDir.path) {
                let writeRes = cLib.createVirtualAsset(
                    kind: .markdownNote,
                    name: "ShouldBeBlocked",
                    bodyText: "blocked under conflict",
                    journalDir: nil
                )
                conflictWriteBlocked = (writeRes?["status"] as? String) != "success"
                conflictReadOnlyOk = !cLib.isWritable && cLib.itemCount == 2 && (conflictProbe?.hasSyncConflict == true)
            }
        }
        let dbBytesAfterConflict = (try? Data(contentsOf: catalogURL)) ?? Data()
        let shaAfterConflict = SHA256.hash(data: dbBytesAfterConflict).map { String(format: "%02x", $0) }.joined()
        let zeroWriteUnderConflict = !shaBeforeConflict.isEmpty && shaBeforeConflict == shaAfterConflict
            && E2EProbeUtil.sqliteScalarInt64(dbPath: catalogURL.path, sql: "PRAGMA user_version;") == 4

        let migrationOk = openedCount == 2
            && reopenCount == 2
            && v3VersionAfter == 4
            && v3TablesCount == 7
            && !hasFtsTable
            && migratedRawTraits == 8
            && abs((migratedAudioBpm ?? 0) - 128.0) < 0.01
            && manifestFormatVerAfter == 4

        let passed = backupExistsAndValid && migrationOk && idempotentNoExtraBackup
            && conflictReadOnlyOk && conflictWriteBlocked && zeroWriteUnderConflict

        let detail = passed
            ? "v2->v3 upgraded with VACUUM INTO backup (\(backupFileName ?? ""), \(backupSizeBytes)B, v2 integrity=ok), 7 tables, traits/bpm preserved, manifest v3, idempotent reopen, and sync-conflict read-only 0-byte mutation"
            : "backupOk=\(backupExistsAndValid)(file=\(backupFileName ?? "nil"),sz=\(backupSizeBytes)) migOk=\(migrationOk)(v=\(String(describing: v3VersionAfter)),tbls=\(String(describing: v3TablesCount)),fts=\(hasFtsTable),traits=\(String(describing: migratedRawTraits)),bpm=\(String(describing: migratedAudioBpm)),mf=\(manifestFormatVerAfter)) idem=\(idempotentNoExtraBackup) conflictRO=\(conflictReadOnlyOk) blk=\(conflictWriteBlocked) zeroWrite=\(zeroWriteUnderConflict) lid=\(libraryId)"

        return ProbeCaseOutcome(
            passed: passed,
            detail: detail,
            metrics: [
                "backup_bytes": Int(backupSizeBytes),
                "schema_version_after": Int(v3VersionAfter ?? -1),
                "v3_tables_count": Int(v3TablesCount ?? 0),
            ]
        )
    }
}

// MARK: - Case 2: Virtual Asset CRUD + True Undo/Redo + virtual.materialize + In-Place state_attachments/ Zero Pollution

@MainActor
private func runV09VirtualCrudUndoRedoMaterializeAndInPlaceZeroPollution(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "v09_base", name: "v09_base_virtual_crud_undo_redo_materialize_and_inplace_zero_pollution") {
        let caseDir = try E2EProbeUtil.makeTempDir("v09_virtual_inplace", under: tempRoot)
        let matOutDir = try E2EProbeUtil.makeTempDir("MaterializedOpenFiles", under: caseDir)
        let inPlaceRoot = try E2EProbeUtil.makeTempDir("UserInPlaceDir", under: caseDir)
        let inPlaceMatOut = try E2EProbeUtil.makeTempDir("InPlaceMatOut", under: caseDir)
        let cacheDir = try E2EProbeUtil.makeTempDir("cache", under: caseDir)
        let libURL = try E2EProbeUtil.makeTempManagedLib(under: caseDir, name: "VirtualVault")
        let fm = FileManager.default

        let lib = try E2EProbeUtil.unwrap(
            TroveLibraryHandle(path: libURL.path, cacheDir: cacheDir.path),
            "failed creating/opening VirtualVault.trovelib"
        )

        // 1. Create 4 virtual asset kinds (Prompt / Palette / Code Snippet / Web Bookmark)
        let origPromptBody = "A {{style}} portrait under {{lighting}} lighting"
        let updatedPromptBody = "Updated {{style}} cinema frame with {{mood}} tone"

        let promptId = E2EProbeUtil.extractId(from: lib.createVirtualAsset(
            kind: .promptTemplate, name: "HeroPrompt", bodyText: origPromptBody, tags: ["ai-prompt"], journalDir: nil
        ))
        let paletteId = E2EProbeUtil.extractId(from: lib.createVirtualAsset(
            kind: .palette, name: "StudioPalette", bodyText: "#FF3366 #112233 #33CCAA",
            bodyJson: ["colors": ["#FF3366", "#112233", "#33CCAA"]], journalDir: nil
        ))
        let codeId = E2EProbeUtil.extractId(from: lib.runAction(
            name: "virtual.create",
            params: [
                "payload_kind": "code_snippet",
                "name": "GlowShader",
                "body_text": "float glow(float x) { return x * x; }",
                "code_lang": "glsl",
            ],
            dryRun: false,
            journalDir: nil
        ))
        let bookmarkId = E2EProbeUtil.extractId(from: lib.createVirtualAsset(
            kind: .webBookmark, name: "RefSite", bodyText: "https://example.org/showcase",
            url: "https://example.org/showcase", journalDir: nil
        ))

        let createOk = !promptId.isEmpty && !paletteId.isEmpty && !codeId.isEmpty && !bookmarkId.isEmpty && lib.itemCount == 4

        func findIdx(_ id: String) -> UInt32? {
            lib.allItemIds().firstIndex(of: id).map(UInt32.init)
        }

        // 2. Edit prompt + True Undo/Redo roundtrip
        let updRes = lib.updateVirtualAsset(id: promptId, bodyText: updatedPromptBody, journalDir: nil)
        let bodyAfterUpdate = findIdx(promptId).flatMap { TroveLibraryHandle.parsePayload(from: lib.itemDetailDict(itemIdx: $0))?.bodyText }
        let undoRes = lib.undo(journalDir: nil)
        let bodyAfterUndo = findIdx(promptId).flatMap { TroveLibraryHandle.parsePayload(from: lib.itemDetailDict(itemIdx: $0))?.bodyText }
        let redoRes = lib.redo()
        let bodyAfterRedo = findIdx(promptId).flatMap { TroveLibraryHandle.parsePayload(from: lib.itemDetailDict(itemIdx: $0))?.bodyText }

        let undoRedoOk = (updRes?["status"] as? String) == "success"
            && bodyAfterUpdate == updatedPromptBody
            && (undoRes?["status"] as? String) == "success"
            && bodyAfterUndo == origPromptBody
            && (redoRes?["status"] as? String) == "success"
            && bodyAfterRedo == updatedPromptBody

        // 3. virtual.materialize 1:1 open-file export for all 4 kinds
        func materializeFiles(id: String, outDir: URL) -> [String] {
            guard let r = lib.runAction(
                name: "virtual.materialize",
                params: ["iid": id, "out_dir": outDir.path],
                dryRun: false,
                journalDir: nil
            ), (r["status"] as? String) == "success" else { return [] }
            let data = (r["data"] as? [String: Any]) ?? [:]
            let result = (data["result"] as? [String: Any]) ?? data
            return (result["files"] as? [String]) ?? []
        }

        let promptFiles = materializeFiles(id: promptId, outDir: matOutDir)
        let paletteFiles = materializeFiles(id: paletteId, outDir: matOutDir)
        let codeFiles = materializeFiles(id: codeId, outDir: matOutDir)
        let bookmarkFiles = materializeFiles(id: bookmarkId, outDir: matOutDir)

        let promptFileOk = promptFiles.first.map { p in
            p.hasSuffix(".prompt.md")
                && ((try? String(contentsOfFile: p, encoding: .utf8))?.contains("kind: prompt_template") == true)
                && ((try? String(contentsOfFile: p, encoding: .utf8))?.contains(updatedPromptBody) == true)
        } ?? false
        let paletteFileOk = paletteFiles.first.map { p in
            p.hasSuffix(".tokens.json")
                && ((try? String(contentsOfFile: p, encoding: .utf8))?.contains("#FF3366") == true)
        } ?? false
        let codeFileOk = codeFiles.first.map { p in
            p.hasSuffix(".glsl")
                && ((try? String(contentsOfFile: p, encoding: .utf8))?.contains("float glow") == true)
        } ?? false
        let bookmarkUrlFile = bookmarkFiles.first(where: { $0.hasSuffix(".url") })
        let bookmarkWeblocFile = bookmarkFiles.first(where: { $0.hasSuffix(".webloc") })
        let bookmarkFileOk = (bookmarkUrlFile.flatMap { try? String(contentsOfFile: $0, encoding: .utf8) }?.contains("[InternetShortcut]") == true)
            && (bookmarkWeblocFile.flatMap { try? String(contentsOfFile: $0, encoding: .utf8) }?.contains("<key>URL</key>") == true)
        let materializeOk = promptFileOk && paletteFileOk && codeFileOk && bookmarkFileOk

        // 4. In-Place virtual bookmark with `state_attachments/` cover -> 0-byte directory pollution
        let seedPng = inPlaceRoot.appendingPathComponent("seed_inplace.png")
        try E2EProbeUtil.expect(
            E2EProbeUtil.writeSyntheticImage(to: seedPng, width: 64, height: 64, r: 60, g: 140, b: 220, type: .png),
            "failed setting up/opening In-Place root"
        )
        let ipLib = try E2EProbeUtil.unwrap(
            TroveLibraryHandle.openInPlace(rootDir: inPlaceRoot.path),
            "failed setting up/opening In-Place root"
        )

        let ipSummary = ipLib.summaryDict()
        let ipLibId = (ipSummary?["library_id"] as? String)
            ?? (ipSummary?["library_key"] as? String)
            ?? ""
        let stateAttRel = "state_attachments/bookmark_cover.png"
        let resolvedCoverPath = MediaDecodePipeline.resolveStateAttachmentPath(stateAttRel, libraryId: ipLibId)
        let traversalBlocked = MediaDecodePipeline.resolveStateAttachmentPath("state_attachments/../escape.png", libraryId: ipLibId) == nil

        var coverWrittenOk = false
        if let resolvedCoverPath {
            let coverURL = URL(fileURLWithPath: resolvedCoverPath)
            try? fm.createDirectory(at: coverURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            coverWrittenOk = E2EProbeUtil.writeSyntheticImage(to: coverURL, width: 48, height: 48, r: 230, g: 90, b: 50, type: .png)
        }

        let ipBmId = E2EProbeUtil.extractId(from: ipLib.runAction(
            name: "virtual.create",
            params: [
                "payload_kind": "web_bookmark",
                "name": "InPlaceBookmark",
                "body_text": "https://example.org/inplace",
                "url": "https://example.org/inplace",
                "thumb_rel_path": stateAttRel,
            ],
            dryRun: false,
            journalDir: nil
        ))
        _ = ipLib.reconcilePaths(fullScan: true)
        let ipBmIdx = ipLib.allItemIds().firstIndex(of: ipBmId).map(UInt32.init)
        let ipBmDetail = ipBmIdx.flatMap { ipLib.itemDetailDict(itemIdx: $0) }
        let ipBmNotMissing = ((ipBmDetail?["isMissing"] as? Bool) ?? (ipBmDetail?["is_missing"] as? Bool) ?? false) == false

        // Assert virtual.materialize refuses writing inside In-Place user folder, while succeeding externally
        let matInsideBlocked = (ipLib.runAction(
            name: "virtual.materialize",
            params: ["iid": ipBmId, "out_dir": inPlaceRoot.path],
            dryRun: false,
            journalDir: nil
        )?["status"] as? String) != "success"
        let matOutsideOk = (ipLib.runAction(
            name: "virtual.materialize",
            params: ["iid": ipBmId, "out_dir": inPlaceMatOut.path],
            dryRun: false,
            journalDir: nil
        )?["status"] as? String) == "success"

        // Enumerate entire UserInPlaceDir recursively: MUST contain ONLY `seed_inplace.png`
        var userDirEntries: [String] = []
        if let en = fm.enumerator(at: inPlaceRoot, includingPropertiesForKeys: nil) {
            while let u = en.nextObject() as? URL {
                userDirEntries.append(u.lastPathComponent)
            }
        }
        let inPlaceZeroPollutionOk = !ipLibId.isEmpty
            && !ipBmId.isEmpty
            && coverWrittenOk
            && traversalBlocked
            && ipLib.itemCount == 2
            && ipBmNotMissing
            && matInsideBlocked
            && matOutsideOk
            && userDirEntries == ["seed_inplace.png"]

        let passed = createOk && undoRedoOk && materializeOk && inPlaceZeroPollutionOk
        let detail = passed
            ? "Virtual 4-kind CRUD + Undo/Redo + open-file materialize (.prompt.md/.tokens.json/.glsl/.url+.webloc) + In-Place state_attachments/ 0-byte directory pollution verified"
            : "create=\(createOk)(cnt=\(lib.itemCount)) undoRedo=\(undoRedoOk) mat=\(materializeOk)(p=\(promptFileOk),pal=\(paletteFileOk),c=\(codeFileOk),bm=\(bookmarkFileOk)) ipZero=\(inPlaceZeroPollutionOk)(lid=\(ipLibId),cov=\(coverWrittenOk),trav=\(traversalBlocked),cnt=\(ipLib.itemCount),missOk=\(ipBmNotMissing),blkIn=\(matInsideBlocked),extOut=\(matOutsideOk),entries=\(userDirEntries))"

        return ProbeCaseOutcome(
            passed: passed,
            detail: detail,
            metrics: [
                "virtual_items_created": lib.itemCount,
                "inplace_dir_files": userDirEntries.count,
            ]
        )
    }
}

// MARK: - Case 3: V4 (72 B) / V3 (52 B) Bitfields + Group By Domain + Slot #78 trove_items_card_meta_slab Perf

@MainActor
private func runV09LayoutBitfieldsAndCardMetaSlabPerf(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "v09_base", name: "v09_base_v4_v3_layout_bitfields_and_card_meta_slab_perf") {
        let caseDir = try E2EProbeUtil.makeTempDir("v09_layout_slab", under: tempRoot)
        let seedsDir = try E2EProbeUtil.makeTempDir("Seeds", under: caseDir)
        let cacheDir = try E2EProbeUtil.makeTempDir("cache", under: caseDir)

        // Hard C-ABI byte layout invariants
        let v4Size = MemoryLayout<TroveCardRectV4>.size
        let v3Size = MemoryLayout<TroveCardRect>.size
        let paramsSize = MemoryLayout<TroveLayoutParamsV3>.size
        let abiSizesOk = (v4Size == 72) && (v3Size == 52) && (paramsSize == 40) && (MediaKind.model3d.rawValue == 8)

        let libURL = try E2EProbeUtil.makeTempManagedLib(under: caseDir, name: "SlabVault")
        let lib = try E2EProbeUtil.unwrap(
            TroveLibraryHandle(path: libURL.path, cacheDir: cacheDir.path),
            "failed creating/opening SlabVault.trovelib"
        )

        // Seed 10 raster PNGs (2 will be grouped into a compound bundle, 8 stay pure atomic rasters)
        var pngPaths: [String] = []
        for i in 0..<10 {
            let u = seedsDir.appendingPathComponent(String(format: "img_%02d.png", i))
            try E2EProbeUtil.expect(
                E2EProbeUtil.writeSyntheticImage(
                    to: u, width: 64, height: 48,
                    r: UInt8(40 + i * 18), g: UInt8(90 + i * 10), b: UInt8(210 - i * 12),
                    type: .png
                ),
                "failed writing seed PNG \(i)"
            )
            pngPaths.append(u.path)
        }
        let impRes = lib.runAction(name: "import.files", params: ["paths": pngPaths], dryRun: false, journalDir: nil)
        try E2EProbeUtil.expect(
            (impRes?["status"] as? String) == "success" && lib.itemCount == 10,
            "seed import failed: count=\(lib.itemCount)"
        )

        let initialIds = lib.allItemIds()
        let compoundPrimaryId = initialIds[0]
        let compoundMemberId = initialIds[1]
        let groupRes = lib.groupCompound(
            ids: [compoundPrimaryId, compoundMemberId],
            kind: .rawJpgPair,
            primaryId: compoundPrimaryId,
            journalDir: nil
        )
        let promptId = E2EProbeUtil.extractId(from: lib.createVirtualAsset(
            kind: .promptTemplate, name: "PromptCard", bodyText: "Portrait of {{hero}} in {{city}}", journalDir: nil
        ))
        let paletteId = E2EProbeUtil.extractId(from: lib.createVirtualAsset(
            kind: .palette, name: "SwatchCard", bodyText: "#E63946 #457B9D",
            bodyJson: ["colors": ["#E63946", "#457B9D"]], journalDir: nil
        ))

        try E2EProbeUtil.expect(
            (groupRes?["status"] as? String) == "success" && !promptId.isEmpty && !paletteId.isEmpty,
            "compound/virtual setup or V4/V3 domain layout failed"
        )
        let qh = try E2EProbeUtil.unwrap(lib.runQueryV2(sort: "btime_desc"), "compound/virtual setup or V4/V3 domain layout failed")
        let layV4 = try E2EProbeUtil.unwrap(
            lib.computeLayoutV4(
                query: qh, viewportWidth: 1200, cardWidth: 220, gapX: 12, gapY: 14,
                captionHeight: 24, padX: 16, padTop: 14, padBottom: 24,
                mode: .masonry, groupBy: .domain
            ),
            "compound/virtual setup or V4_ex domain layout failed"
        )
        let abiInfo = TroveLibraryHandle.abiInfo()
        let abiHandshakeOk = (abiInfo?.abi_major == 1)
            && (abiInfo?.schema_version == 4)
            && (abiInfo?.rect_v4_size == UInt32(v4Size))
            && (abiInfo?.params_v3_size == UInt32(paramsSize))
        let terrainSum = layV4.terrainBuckets.reduce(UInt32(0)) { $0 &+ $1.count }

        var idxById: [String: UInt32] = [:]
        for i in 0..<lib.itemCount {
            if let iid = lib.itemId(itemIdx: UInt32(i)) { idxById[iid] = UInt32(i) }
        }
        let compIdx = try E2EProbeUtil.unwrap(idxById[compoundPrimaryId], "missing expected indices in idxById")
        let promptIdx = try E2EProbeUtil.unwrap(idxById[promptId], "missing expected indices in idxById")
        let palIdx = try E2EProbeUtil.unwrap(idxById[paletteId], "missing expected indices in idxById")
        let rasterIdx = try E2EProbeUtil.unwrap(idxById[initialIds[2]], "missing expected indices in idxById")

        let r4Comp = layV4.rectV4(for: compIdx)
        let r4Prompt = layV4.rectV4(for: promptIdx)
        let r4Pal = layV4.rectV4(for: palIdx)
        let r4Raster = layV4.rectV4(for: rasterIdx)

        let r3Comp = layV4.rect(for: compIdx)
        let r3Prompt = layV4.rect(for: promptIdx)
        let r3AdaptedComp = r3Comp.map(TroveCardRectV4.fromLegacy)

        let v4BitsOk = abiHandshakeOk
            && (Int(terrainSum) == layV4.count)
            && (layV4.terrainBuckets.count == Int(TROVE_TERRAIN_BUCKETS_MAX))
            && (r4Comp?.isCompound == true)
            && (r4Comp?.representation == .compound)
            && (r4Comp?.compoundKind == .rawJpgPair)
            && (r4Comp?.stack_count == 0) // stack_count NEVER conflated with compound member count
            && (r4Prompt?.isVirtual == true)
            && (r4Prompt?.assetDomain == .textCode)
            && (r4Prompt?.cardGrammar == .typoText)
            && (r4Pal?.isVirtual == true)
            && (r4Pal?.assetDomain == .creativeAi)
            && (r4Pal?.cardGrammar == .swatchAtom)
            && (r4Raster?.representation == .atomic)
            && (r4Raster?.assetDomain == .visual2d)
            && (r4Raster?.cardGrammar == .visualCanvas)
            && layV4.sections.count >= 3

        let v3MirrorOk = (r3Comp?.representation == .compound)
            && (r3Comp?.compoundKind == .rawJpgPair)
            && (r3Prompt?.representation == .virtual)
            && (r3Prompt?.assetDomain == .textCode)
            && (r3Prompt?.cardGrammar == .typoText)
            && (r3AdaptedComp?.compoundKind == .rawJpgPair)
            && (r3AdaptedComp?.representation == .compound)

        // Benchmark slot #78 trove_items_card_meta_slab across all visible indices (20 iterations)
        let allIndices = (0..<lib.itemCount).map(UInt32.init)
        var slabTimesMs: [Double] = []
        slabTimesMs.reserveCapacity(20)
        var lastSlab: [WallCardMeta?] = []
        for _ in 0..<20 {
            let ts = CFAbsoluteTimeGetCurrent()
            lastSlab = lib.itemsCardMetaSlab(itemIndices: allIndices, fieldsMask: CardMetaSlabMask.all)
            slabTimesMs.append((CFAbsoluteTimeGetCurrent() - ts) * 1000.0)
        }
        slabTimesMs.sort()
        let slabP50Ms = verifyPercentile(slabTimesMs, 0.50)

        // Pure raster atomic cards MUST return 0-byte slice (`nil`)
        let rasterIndices: [UInt32] = initialIds.dropFirst(2).compactMap { idxById[$0] }
        let pureRastersAllNil = rasterIndices.count == 8 && rasterIndices.allSatisfy { idx in
            Int(idx) < lastSlab.count && lastSlab[Int(idx)] == nil
        }
        let compMeta = lastSlab[Int(compIdx)]
        let promptMeta = lastSlab[Int(promptIdx)]
        let palMeta = lastSlab[Int(palIdx)]

        let slabSemanticOk = pureRastersAllNil
            && (compMeta?.memberCount == 2)
            && (compMeta?.compoundKind == .rawJpgPair)
            && !(promptMeta?.excerpt?.isEmpty ?? true)
            && ((promptMeta?.variableCount ?? 0) >= 2)
            && ((palMeta?.swatches.count ?? 0) == 2)

        let passed = abiSizesOk && v4BitsOk && v3MirrorOk && slabSemanticOk
        let detail = passed
            ? "C-ABI sizes (V4=72B, V3=52B, Params=40B), V4/V3 domain+grammar+compound bitfields, domain sections=\(layV4.sections.count), and #78 card_meta_slab (8/8 rasters 0B, P50=\(slabP50Ms)ms) verified"
            : "abi=\(abiSizesOk)(\(v4Size)/\(v3Size)/\(paramsSize)) v4=\(v4BitsOk)(sec=\(layV4.sections.count),comp=\(String(describing: r4Comp?.compoundKind)),stk=\(String(describing: r4Comp?.stack_count)),pr=\(String(describing: r4Prompt?.cardGrammar)),pal=\(String(describing: r4Pal?.cardGrammar))) v3=\(v3MirrorOk) slab=\(slabSemanticOk)(rastersNil=\(pureRastersAllNil),mc=\(String(describing: compMeta?.memberCount)),vars=\(String(describing: promptMeta?.variableCount)),sw=\(palMeta?.swatches.count ?? 0),p50=\(slabP50Ms)ms)"

        return ProbeCaseOutcome(
            passed: passed,
            detail: detail,
            metrics: [
                "v4_rect_bytes": v4Size,
                "v3_rect_bytes": v3Size,
                "domain_sections": layV4.sections.count,
                "card_meta_slab_p50_ms": slabP50Ms,
            ]
        )
    }
}

// MARK: - Case 4: SVGSanitizer Attack/Defense Matrix (<script>, on*, <!ENTITY, javascript:, https://, <use> cycle)

@MainActor
private func runV09SVGSanitizerAttackDefenseMatrix(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "v09_base", name: "v09_base_svg_sanitizer_attack_defense_matrix") {
        // 1) Clean SVG passes and rasterizes via MediaImageDecoder
        let cleanSVG = Data("""
        <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64" width="64" height="64">
          <defs><linearGradient id="g1"><stop offset="0%" stop-color="#3366FF"/><stop offset="100%" stop-color="#22CCAA"/></linearGradient></defs>
          <circle cx="32" cy="32" r="26" fill="url(#g1)"/>
        </svg>
        """.utf8)
        let cleanOut = SVGSanitizer.sanitize(cleanSVG)
        let cleanStr = cleanOut.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        let cleanRaster = MediaImageDecoder.rasterizeSVG(data: cleanSVG, targetPixelSize: 64)
        let cleanOk = cleanOut != nil && cleanStr.contains("<circle") && cleanStr.contains("url(#g1)")
            && (cleanRaster?.width ?? 0) > 0 && (cleanRaster?.height ?? 0) > 0

        // 2) <script> stripped
        let scriptSVG = Data("""
        <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24">
          <script>alert('xss')</script>
          <rect width="24" height="24" fill="#112233"/>
        </svg>
        """.utf8)
        let scriptStr = SVGSanitizer.sanitize(scriptSVG).flatMap { String(data: $0, encoding: .utf8) } ?? ""
        let scriptBlockedOk = !scriptStr.isEmpty && !scriptStr.lowercased().contains("<script") && !scriptStr.contains("alert(") && scriptStr.contains("<rect")

        // 3) Inline on* event handlers stripped
        let eventSVG = Data("""
        <svg xmlns="http://www.w3.org/2000/svg" onload="steal()" viewBox="0 0 24 24">
          <rect width="24" height="24" onclick="pwn()" onmouseover="exfil()" fill="#445566"/>
        </svg>
        """.utf8)
        let eventStr = SVGSanitizer.sanitize(eventSVG).flatMap { String(data: $0, encoding: .utf8) } ?? ""
        let eventBlockedOk = !eventStr.isEmpty
            && !eventStr.lowercased().contains("onload")
            && !eventStr.lowercased().contains("onclick")
            && !eventStr.lowercased().contains("onmouseover")

        // 4) XXE <!ENTITY / internal DTD subset -> fail-closed nil
        let xxeSVG = Data("""
        <?xml version="1.0"?>
        <!DOCTYPE svg [ <!ENTITY xxe SYSTEM "file:///etc/passwd"> ]>
        <svg xmlns="http://www.w3.org/2000/svg"><text>&xxe;</text></svg>
        """.utf8)
        let xxeBlockedOk = SVGSanitizer.sanitize(xxeSVG) == nil

        // 5) javascript: URI in href / xlink:href / obfuscated tab
        let jsUriSVG = Data("""
        <svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" viewBox="0 0 24 24">
          <a href="javascript:alert(1)" xlink:href="java&#9;script:alert(2)"><rect width="10" height="10"/></a>
        </svg>
        """.utf8)
        let jsUriStr = SVGSanitizer.sanitize(jsUriSVG).flatMap { String(data: $0, encoding: .utf8) } ?? ""
        let jsUriBlockedOk = !jsUriStr.isEmpty && !jsUriStr.lowercased().contains("javascript:") && !jsUriStr.contains("alert(")

        // 6) External https:// and file:// exfiltration in <image> and inline CSS url(...)
        let extUrlSVG = Data("""
        <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24">
          <image href="https://evil.example/pixel.png" width="24" height="24"/>
          <rect width="24" height="24" style="fill: url(https://evil.example/css.png); background: url(file:///etc/hosts)"/>
        </svg>
        """.utf8)
        let extUrlStr = SVGSanitizer.sanitize(extUrlSVG).flatMap { String(data: $0, encoding: .utf8) } ?? ""
        let extUrlBlockedOk = !extUrlStr.isEmpty
            && !extUrlStr.contains("evil.example")
            && !extUrlStr.lowercased().contains("file://")

        // 7) <use> cycle (#a -> #b -> #a) -> fail-closed nil
        let useCycleSVG = Data("""
        <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24">
          <defs>
            <g id="a"><use href="#b"/></g>
            <g id="b"><use href="#a"/></g>
          </defs>
          <use href="#a"/>
        </svg>
        """.utf8)
        let useCycleBlockedOk = SVGSanitizer.sanitize(useCycleSVG) == nil

        // 8) <use> expansion bomb (>512 expansions) -> fail-closed nil
        let useBombSVG = Data("""
        <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24">
          <defs>
            <g id="u0"><rect width="1" height="1"/></g>
            <g id="u1"><use href="#u0"/><use href="#u0"/><use href="#u0"/><use href="#u0"/></g>
            <g id="u2"><use href="#u1"/><use href="#u1"/><use href="#u1"/><use href="#u1"/></g>
            <g id="u3"><use href="#u2"/><use href="#u2"/><use href="#u2"/><use href="#u2"/></g>
            <g id="u4"><use href="#u3"/><use href="#u3"/><use href="#u3"/><use href="#u3"/></g>
            <g id="u5"><use href="#u4"/><use href="#u4"/><use href="#u4"/><use href="#u4"/></g>
          </defs>
          <use href="#u5"/>
        </svg>
        """.utf8)
        let useBombBlockedOk = SVGSanitizer.sanitize(useBombSVG) == nil

        // 9) <foreignObject> stripped & maxBytes enforced
        let foreignSVG = Data("""
        <svg xmlns="http://www.w3.org/2000/svg"><foreignObject><body xmlns="http://www.w3.org/1999/xhtml"><iframe src="https://evil.example"/></body></foreignObject><circle r="5"/></svg>
        """.utf8)
        let foreignStr = SVGSanitizer.sanitize(foreignSVG).flatMap { String(data: $0, encoding: .utf8) } ?? ""
        let foreignBlockedOk = !foreignStr.isEmpty && !foreignStr.lowercased().contains("foreignobject") && !foreignStr.lowercased().contains("iframe")
        let maxBytesBlockedOk = SVGSanitizer.sanitize(cleanSVG, maxBytes: 16) == nil

        let passed = cleanOk && scriptBlockedOk && eventBlockedOk && xxeBlockedOk
            && jsUriBlockedOk && extUrlBlockedOk && useCycleBlockedOk && useBombBlockedOk
            && foreignBlockedOk && maxBytesBlockedOk

        let detail = passed
            ? "SVGSanitizer 10/10 matrix passed: clean raster, <script>, on*, <!ENTITY XXE, javascript:, https/file exfil, <use> cycle/bomb, <foreignObject>, maxBytes"
            : "clean=\(cleanOk) script=\(scriptBlockedOk) event=\(eventBlockedOk) xxe=\(xxeBlockedOk) jsUri=\(jsUriBlockedOk) extUrl=\(extUrlBlockedOk) cycle=\(useCycleBlockedOk) bomb=\(useBombBlockedOk) foreign=\(foreignBlockedOk) maxB=\(maxBytesBlockedOk)"

        return ProbeCaseOutcome(passed: passed, detail: detail, metrics: ["checks_passed": passed ? 10 : 0])
    }
}

// MARK: - Case 5: In-Place --mcp v3 Read Tools + NO_MCP Zero-Leak + Bidirectional asset_links + virtual.materialize Blocked

@MainActor
private func runV09McpV3ToolsNoMcpZeroLeakAndLinksIsolation(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "v09_base", name: "v09_base_mcp_v3_tools_no_mcp_zero_leak_and_links_isolation") {
        let caseDir = try E2EProbeUtil.makeTempDir("v09_mcp_v3", under: tempRoot)
        let seedsDir = try E2EProbeUtil.makeTempDir("Seeds", under: caseDir)
        let mcpStateDir = try E2EProbeUtil.makeTempDir("mcp_state", under: caseDir)
        let cacheDir = try E2EProbeUtil.makeTempDir("cache", under: caseDir)

        let pubImgA = seedsDir.appendingPathComponent("pub_comp_a.png")
        let pubImgB = seedsDir.appendingPathComponent("pub_comp_b.png")
        let secImg = seedsDir.appendingPathComponent("sec_hidden.png")
        let libURL = try E2EProbeUtil.makeTempManagedLib(under: caseDir, name: "McpV3Vault")
        try E2EProbeUtil.expect(
            E2EProbeUtil.writeSyntheticImage(to: pubImgA, width: 64, height: 64, r: 50, g: 160, b: 220, type: .png)
                && E2EProbeUtil.writeSyntheticImage(to: pubImgB, width: 64, height: 64, r: 70, g: 180, b: 140, type: .png)
                && E2EProbeUtil.writeSyntheticImage(to: secImg, width: 64, height: 64, r: 220, g: 50, b: 50, type: .png),
            "failed setting up McpV3Vault.trovelib"
        )
        let lib = try E2EProbeUtil.unwrap(
            TroveLibraryHandle(path: libURL.path, cacheDir: cacheDir.path),
            "failed setting up McpV3Vault.trovelib"
        )

        let pubFolderId = E2EProbeUtil.extractId(from: lib.runAction(name: "folder.create", params: ["name": "PublicMcpV3"], dryRun: false, journalDir: nil))
        let secFolderId = E2EProbeUtil.extractId(from: lib.runAction(name: "folder.create", params: ["name": "SecretMcpV3NDA"], dryRun: false, journalDir: nil))
        _ = lib.runAction(
            name: "folder.set_privacy",
            params: ["fid": secFolderId, "ai_indexing_allowed": false, "mcp_visible": false, "cloud_ai_allowed": false],
            dryRun: false,
            journalDir: nil
        )

        let pubIds = E2EProbeUtil.extractImportedIds(from: lib.runAction(
            name: "import.files", params: ["paths": [pubImgA.path, pubImgB.path], "folder_id": pubFolderId], dryRun: false, journalDir: nil
        ))
        let secIds = E2EProbeUtil.extractImportedIds(from: lib.runAction(
            name: "import.files", params: ["paths": [secImg.path], "folder_id": secFolderId], dryRun: false, journalDir: nil
        ))
        try E2EProbeUtil.expect(pubIds.count == 2, "seed imports failed: pub=\(pubIds) sec=\(secIds)")
        let secPngId = try E2EProbeUtil.unwrap(secIds.first, "seed imports failed: pub=\(pubIds) sec=\(secIds)")

        // Group the 2 public images into a Compound Bundle
        let pubCompoundId = pubIds[0]
        let grpRes = lib.groupCompound(ids: pubIds, kind: .projectPreviewPair, primaryId: pubCompoundId, journalDir: nil)

        // Create 1 Public Virtual Prompt & 1 Secret Virtual Prompt (in NO_MCP folder)
        let pubPromptId = E2EProbeUtil.extractId(from: lib.createVirtualAsset(
            kind: .promptTemplate, name: "PublicTemplate",
            bodyText: "Render {{subject}} in {{style}} PUBLIC_V3_NEEDLE_7711", folders: [pubFolderId], journalDir: nil
        ))
        let secPromptId = E2EProbeUtil.extractId(from: lib.createVirtualAsset(
            kind: .promptTemplate, name: "SecretTemplate",
            bodyText: "Confidential {{codename}} SECRET_V3_NDA_9944 SECRET_BODY_ONLY_8855", folders: [secFolderId], journalDir: nil
        ))

        // Link Public Prompt -> Public Compound (visible) AND Public Prompt -> Secret PNG (MUST be hidden bidirectionally!)
        let linkPubRes = lib.runAction(
            name: "asset.link",
            params: ["src_id": pubPromptId, "dst_id": pubCompoundId, "link_kind": "prompt_output"],
            dryRun: false,
            journalDir: nil
        )
        let linkSecRes = lib.runAction(
            name: "asset.link",
            params: ["src_id": pubPromptId, "dst_id": secPngId, "link_kind": "prompt_output"],
            dryRun: false,
            journalDir: nil
        )
        _ = lib.checkpoint(truncate: true)

        try E2EProbeUtil.expect(
            (grpRes?["status"] as? String) == "success"
                && !pubPromptId.isEmpty && !secPromptId.isEmpty
                && (linkPubRes?["status"] as? String) == "success"
                && (linkSecRes?["status"] as? String) == "success",
            "failed seeding compound/prompts/links"
        )

        let mcpRequests: [[String: Any]] = [
            [
                "jsonrpc": "2.0", "id": 1, "method": "initialize",
                "params": ["protocolVersion": "2025-03-26", "capabilities": [:], "clientInfo": ["name": "V09Probe", "version": "1.0"]],
            ],
            ["jsonrpc": "2.0", "method": "notifications/initialized", "params": [:]],
            ["jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": [:]],
            ["jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": [
                "name": "prompt_render",
                "arguments": ["id": pubPromptId, "vars": ["subject": "Dragon", "style": "Sumi-e"]],
            ]],
            ["jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": [
                "name": "prompt_render",
                "arguments": ["id": secPromptId, "vars": ["codename": "ALPHA"]],
            ]],
            ["jsonrpc": "2.0", "id": 5, "method": "tools/call", "params": [
                "name": "prompt_render",
                "arguments": ["id": "NONEXISTENT_ID_9999", "vars": ["codename": "ALPHA"]],
            ]],
            ["jsonrpc": "2.0", "id": 6, "method": "tools/call", "params": [
                "name": "text_search",
                "arguments": ["q": "PUBLIC_V3_NEEDLE_7711"],
            ]],
            ["jsonrpc": "2.0", "id": 7, "method": "tools/call", "params": [
                "name": "text_search",
                "arguments": ["q": "SECRET_V3_NDA_9944"],
            ]],
            ["jsonrpc": "2.0", "id": 8, "method": "tools/call", "params": [
                "name": "compound_members",
                "arguments": ["id": pubCompoundId],
            ]],
            ["jsonrpc": "2.0", "id": 9, "method": "tools/call", "params": [
                "name": "compound_members",
                "arguments": ["id": secPngId],
            ]],
            ["jsonrpc": "2.0", "id": 10, "method": "tools/call", "params": [
                "name": "item_get",
                "arguments": ["id": pubPromptId],
            ]],
            ["jsonrpc": "2.0", "id": 11, "method": "tools/call", "params": [
                "name": "virtual_materialize",
                "arguments": ["iid": pubPromptId, "out_dir": caseDir.path],
            ]],
            ["jsonrpc": "2.0", "id": 12, "method": "tools/call", "params": [
                "name": "virtual.materialize",
                "arguments": ["iid": pubPromptId, "out_dir": caseDir.path],
            ]],
        ]

        let mcpExec = await Task.detached(priority: .userInitiated) {
            E2EProbeUtil.runInPlaceMCP(
                libraryPath: libURL.path,
                requests: mcpRequests,
                allowWrite: true,
                stateDir: mcpStateDir.path
            )
        }.value

        func parseTool(_ reqId: Int) -> (obj: [String: Any]?, text: String, isError: Bool) {
            E2EProbeUtil.parseMCPToolResult(mcpExec.responses[reqId])
        }

        let toolNames: Set<String> = {
            let res = mcpExec.responses[2]?["result"] as? [String: Any]
            let tools = (res?["tools"] as? [[String: Any]]) ?? []
            return Set(tools.compactMap { $0["name"] as? String })
        }()
        let toolsOk = Set(["prompt_render", "text_search", "compound_members", "archive_inspect"]).isSubset(of: toolNames)
            && !toolNames.contains("virtual_materialize")
            && !toolNames.contains("virtual.materialize")

        let pubRender = parseTool(3)
        let pubRenderOk = !pubRender.isError
            && ((pubRender.obj?["rendered"] as? String)?.contains("Render Dragon in Sumi-e") == true)

        let secRender = parseTool(4)
        let nonExistRender = parseTool(5)
        let zeroOracleOk = secRender.isError
            && nonExistRender.isError
            && secRender.text.replacingOccurrences(of: secPromptId, with: "<ID>")
                == nonExistRender.text.replacingOccurrences(of: "NONEXISTENT_ID_9999", with: "<ID>")

        let pubText = parseTool(6)
        let pubTextMatches = (pubText.obj?["matches"] as? [[String: Any]]) ?? []
        let pubTextOk = !pubText.isError && pubTextMatches.contains(where: { ($0["assetId"] as? String) == pubPromptId || ($0["id"] as? String) == pubPromptId })

        let secText = parseTool(7)
        let secTextTotal = (secText.obj?["total"] as? NSNumber)?.intValue ?? -1
        let secTextOk = !secText.isError && secTextTotal == 0

        let pubComp = parseTool(8)
        let pubCompMembers = (pubComp.obj?["members"] as? [[String: Any]]) ?? []
        let pubCompOk = !pubComp.isError && pubCompMembers.count == 2
        let secCompBlockedOk = parseTool(9).isError

        let pubItemGet = parseTool(10)
        let pubLinks = (pubItemGet.obj?["links"] as? [[String: Any]]) ?? []
        let linkTargets = pubLinks.compactMap { ($0["dstAssetId"] as? String) ?? ($0["dst_asset_id"] as? String) }
        let linksIsolationOk = !pubItemGet.isError && linkTargets.contains(pubCompoundId) && !linkTargets.contains(secPngId)

        let matBlockedOk = parseTool(11).isError && parseTool(12).isError

        // 0-byte privacy leak scan across ENTIRE stdout
        let unconditionalSentinels = ["SECRET_BODY_ONLY_8855", "SecretTemplate", "SecretMcpV3NDA", "sec_hidden"]
        var leaked = unconditionalSentinels.filter { mcpExec.rawStdout.contains($0) }
        for line in mcpExec.rawStdout.split(separator: "\n") {
            let s = String(line)
            guard let d = s.data(using: .utf8),
                  let obj = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
                  let idNum = obj["id"] as? NSNumber
            else { continue }
            let reqId = idNum.intValue
            if reqId != 4 && s.contains(secPromptId) { leaked.append("secPromptId@\(reqId)") }
            if reqId != 9 && s.contains(secPngId) { leaked.append("secPngId@\(reqId)") }
            if reqId != 7 && s.contains("SECRET_V3_NDA_9944") {
                leaked.append("SECRET_V3_NDA_9944@\(reqId)")
            } else if reqId == 7 {
                var stripped = secText.obj ?? [:]
                stripped.removeValue(forKey: "query")
                let restStr = (try? JSONSerialization.data(withJSONObject: stripped)).flatMap { String(data: $0, encoding: .utf8) } ?? ""
                if restStr.contains("SECRET_V3_NDA_9944") {
                    leaked.append("SECRET_V3_NDA_9944@7.body")
                }
            }
        }
        let zeroLeakOk = leaked.isEmpty

        let passed = mcpExec.exitCode == 0 && toolsOk && pubRenderOk && zeroOracleOk
            && pubTextOk && secTextOk && pubCompOk && secCompBlockedOk
            && linksIsolationOk && matBlockedOk && zeroLeakOk

        let detail = passed
            ? "In-place --mcp v3 passed: prompt_render/text_search/compound_members, zero-oracle NO_MCP, bidirectional asset_links filter, virtual.materialize blocked, 0-byte leak"
            : "rc=\(mcpExec.exitCode) tools=\(toolsOk) pubRender=\(pubRenderOk) oracle=\(zeroOracleOk) pubTxt=\(pubTextOk) secTxt=\(secTextOk)(\(secTextTotal)) pubComp=\(pubCompOk)(\(pubCompMembers.count)) secComp=\(secCompBlockedOk) links=\(linksIsolationOk)(\(linkTargets)) matBlk=\(matBlockedOk) leaks=\(leaked)"

        return ProbeCaseOutcome(
            passed: passed,
            detail: detail,
            metrics: [
                "mcp_exit_code": Int(mcpExec.exitCode),
                "leaked_tokens": leaked.count,
                "visible_links": linkTargets.count,
            ]
        )
    }
}
#endif
