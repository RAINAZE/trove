#if TROVE_VERIFY
import AppKit
import CoreSpotlight
import CTroveFFI
import Foundation
import Security
import SQLite3
import UniformTypeIdentifiers

// MARK: - Suite: v095 (v0.9.5 Full-Stack E2E Regression Probes)

@MainActor
func runV095RegressionSuite(tempRoot: URL) async -> [E2ECaseResult] {
    [
        await runV095InPlaceConflictScanBoundary(tempRoot: tempRoot),
        await runV095CompoundReconcileLeadStackAndSubtables(tempRoot: tempRoot),
        await runV095TrovePackSubsetPrivacyPruning(tempRoot: tempRoot),
        await runV095CasDedupApfsRevisionsAndSlabBits7To10(tempRoot: tempRoot),
        await runV095BatchAIDslV3ConditionsAigcAndVecModes(tempRoot: tempRoot),
        await runV095Mcp25ToolsetRootsMultiLibContactSheetAndNoMcp(tempRoot: tempRoot),
        await runV095AppcastV2CanonicalSignatureVerification(tempRoot: tempRoot),
        await runV095CoreSpotlightPrivateVaultZeroLeak(tempRoot: tempRoot),
    ]
}

// MARK: - Private Probe Helpers

private func v095LocateRepoRoot() -> URL? {
    let fm = FileManager.default
    let candidates: [URL] = [
        URL(fileURLWithPath: fm.currentDirectoryPath, isDirectory: true),
        URL(fileURLWithPath: CommandLine.arguments.first ?? "", isDirectory: false).deletingLastPathComponent(),
    ]
    for start in candidates {
        var cur = start.standardizedFileURL
        for _ in 0..<8 {
            if fm.fileExists(atPath: cur.appendingPathComponent("trove-rs/Cargo.toml").path)
                && fm.fileExists(atPath: cur.appendingPathComponent("native/TroveMac/Resources").path)
            {
                return cur
            }
            let parent = cur.deletingLastPathComponent()
            if parent.path == cur.path { break }
            cur = parent
        }
    }
    return nil
}

private func v095LocateTroveCliBinary() -> URL? {
    let fm = FileManager.default
    if let envPath = ProcessInfo.processInfo.environment["TROVE_CLI_BIN"]?.trimmingCharacters(in: .whitespacesAndNewlines),
       !envPath.isEmpty,
       fm.isExecutableFile(atPath: envPath)
    {
        return URL(fileURLWithPath: envPath)
    }
    #if arch(x86_64)
    let archTriple = "x86_64-apple-darwin"
    #elseif arch(arm64)
    let archTriple = "aarch64-apple-darwin"
    #else
    let archTriple = ""
    #endif
    var candidates: [URL] = []
    if let root = v095LocateRepoRoot() {
        if let app = E2EProbeUtil.appBundle(in: root) {
            candidates.append(app.appendingPathComponent("Contents/MacOS/trove"))
        }
        candidates.append(root.appendingPathComponent("dist/Trove.app/Contents/MacOS/trove"))
        if !archTriple.isEmpty {
            candidates.append(root.appendingPathComponent("trove-rs/target/\(archTriple)/release/trove"))
        }
        candidates.append(root.appendingPathComponent("trove-rs/target/release/trove"))
        if !archTriple.isEmpty {
            candidates.append(root.appendingPathComponent("trove-rs/target/\(archTriple)/debug/trove"))
        }
        candidates.append(root.appendingPathComponent("trove-rs/target/debug/trove"))
    }
    if let exe = CommandLine.arguments.first, !exe.isEmpty {
        let dir = URL(fileURLWithPath: exe, isDirectory: false).deletingLastPathComponent()
        candidates.append(dir.appendingPathComponent("trove"))
    }
    for u in candidates where fm.isExecutableFile(atPath: u.path) {
        return u
    }
    return nil
}

private func v095RunSubprocess(
    executable: URL,
    arguments: [String],
    env: [String: String]? = nil
) -> (exitCode: Int32, stdout: String, stderr: String) {
    let proc = Process()
    proc.executableURL = executable
    proc.arguments = arguments
    if let env {
        var merged = ProcessInfo.processInfo.environment
        for (k, v) in env { merged[k] = v }
        proc.environment = merged
    }
    let outPipe = Pipe()
    let errPipe = Pipe()
    proc.standardOutput = outPipe
    proc.standardError = errPipe
    do {
        try proc.run()
    } catch {
        return (-1, "", "spawn failed: \(error.localizedDescription)")
    }
    let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
    let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
    proc.waitUntilExit()
    return (
        proc.terminationStatus,
        String(data: outData, encoding: .utf8) ?? "",
        String(data: errData, encoding: .utf8) ?? ""
    )
}

private func v095ParseJSONDict(_ text: String) -> [String: Any]? {
    text.data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
}

private func v095QueryIds(_ lib: TroveLibraryHandle, q: String? = nil, conditionsJSON: String? = nil) -> Set<String> {
    guard let qh = lib.runQueryV2(q: q, conditionsJSON: conditionsJSON) else { return [] }
    var ids = Set<String>()
    for pos in 0..<qh.total {
        if let idx = qh.itemIdx(at: pos), let id = lib.itemId(itemIdx: idx) {
            ids.insert(id)
        }
    }
    return ids
}

private func v095ItemIndexMap(_ lib: TroveLibraryHandle) -> [String: UInt32] {
    var map: [String: UInt32] = [:]
    let total = lib.itemCount
    map.reserveCapacity(total)
    for i in 0..<total {
        let u = UInt32(i)
        if let id = lib.itemId(itemIdx: u) {
            map[id] = u
        }
    }
    return map
}

private func v095SQLiteStringColumn(dbPath: String, sql: String) -> [String] {
    var db: OpaquePointer?
    guard sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
        if let db { sqlite3_close(db) }
        return []
    }
    defer { sqlite3_close(db) }
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
    defer { sqlite3_finalize(stmt) }
    var rows: [String] = []
    while sqlite3_step(stmt) == SQLITE_ROW {
        if let cStr = sqlite3_column_text(stmt, 0) {
            rows.append(String(cString: cStr))
        }
    }
    return rows
}

private func v095NormalizedVector(seed: [Float], dim: Int) -> [Float] {
    var vec = [Float](repeating: 0, count: dim)
    for i in 0..<min(seed.count, dim) {
        vec[i] = seed[i]
    }
    var sumSq: Float = 0
    for v in vec { sumSq += v * v }
    let norm = sqrt(sumSq)
    guard norm > 1e-8 else { return vec }
    return vec.map { $0 / norm }
}

private func v095ExtractMcpImageBlocks(_ resp: [String: Any]?) -> [[String: Any]] {
    guard let result = resp?["result"] as? [String: Any],
          let content = result["content"] as? [[String: Any]]
    else { return [] }
    return content.filter { ($0["type"] as? String) == "image" }
}

private func v095ExtractMcpToolNames(_ resp: [String: Any]?) -> [String] {
    guard let result = resp?["result"] as? [String: Any],
          let tools = result["tools"] as? [[String: Any]]
    else { return [] }
    return tools.compactMap { $0["name"] as? String }
}

// MARK: - 1. In-Place Conflict Scan Boundary (Zero False Read-Only Lock & Zero Disk Touch)

@MainActor
private func runV095InPlaceConflictScanBoundary(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "v095", name: "v095_inplace_conflict_scan_boundary") {
        let fm = FileManager.default
        let caseDir = try E2EProbeUtil.makeTempDir("v095_inplace_conflict_boundary", under: tempRoot)
        let userRoot = try E2EProbeUtil.makeTempDir("UserWorkFolder", under: caseDir)
        let isolatedState = try E2EProbeUtil.makeTempDir("state", under: caseDir)

        let seedImg = userRoot.appendingPathComponent("photo_clean.png")
        try E2EProbeUtil.expect(
            E2EProbeUtil.writeSyntheticImage(to: seedImg, width: 64, height: 64, r: 40, g: 130, b: 220, type: .png),
            "failed to create synthetic photo in In-Place folder"
        )

        // Initial mount & full scan to materialize out-of-library catalog.sqlite under STATE_DIR/inplace/<id>/
        do {
            let initLib = try E2EProbeUtil.unwrap(
                TroveLibraryHandle.openInPlace(rootDir: userRoot.path, stateDir: isolatedState.path),
                "initial openInPlace failed: \(TroveLibraryHandle.lastError()?.displayText ?? "nil")"
            )
            let rep = try E2EProbeUtil.unwrap(initLib.reconcilePaths([], fullScan: true), "initial reconcile failed")
            try E2EProbeUtil.expect(
                initLib.itemCount >= 1,
                "expected >=1 indexed item, got itemCount=\(initLib.itemCount) added=\(rep.added)"
            )
        }

        // Plant Dropbox / Syncthing conflict-named user files directly inside the user's In-Place folder
        let userConflictA = userRoot.appendingPathComponent("draft (Alice's conflicted copy 2026-12-06).psd")
        let userConflictB = userRoot.appendingPathComponent("notes.sync-conflict-20261206-120000.txt")
        let bytesA = Data("PSD_USER_CONTENT_IMMUTABLE".utf8)
        let bytesB = Data("TXT_USER_CONTENT_IMMUTABLE".utf8)
        try bytesA.write(to: userConflictA, options: .atomic)
        try bytesB.write(to: userConflictB, options: .atomic)

        // 1. Probing & reopening In-Place MUST stay writable with zero false-positive conflicts
        let probeClean = try E2EProbeUtil.unwrap(
            TroveLibraryHandle.probeLibrary(path: userRoot.path, stateDir: isolatedState.path),
            "probeLibrary failed"
        )
        try E2EProbeUtil.expect(
            probeClean.kind == .inPlaceFolder && !probeClean.hasSyncConflict && probeClean.conflictFiles.isEmpty && probeClean.writable,
            "In-Place user conflict-named files falsely triggered sync conflict: hasConflict=\(probeClean.hasSyncConflict) writable=\(probeClean.writable) files=\(probeClean.conflictFiles)"
        )

        let catalogPath = try E2EProbeUtil.unwrap(probeClean.catalogPath, "probeLibrary missing catalogPath")
        do {
            let reopenClean = try E2EProbeUtil.unwrap(
                TroveLibraryHandle.openInPlace(rootDir: userRoot.path, stateDir: isolatedState.path),
                "reopenInPlace failed"
            )
            let syncSt = reopenClean.syncStatus()
            try E2EProbeUtil.expect(
                reopenClean.isWritable && syncSt?.hasSyncConflict != true && (syncSt?.conflictFiles.isEmpty ?? true),
                "reopened In-Place should remain writable: isWritable=\(reopenClean.isWritable) syncStatus=\(String(describing: syncSt))"
            )
        }

        // 2. Plant a REAL catalog conflict copy inside STATE_DIR/inplace/<id>/ and resolve it;
        //    only the STATE_DIR conflict copy may be detected/archived while user files stay byte-identical.
        let catalogURL = URL(fileURLWithPath: catalogPath)
        let catalogConflictURL = catalogURL.deletingLastPathComponent().appendingPathComponent("catalog 2.sqlite")
        try fm.copyItem(at: catalogURL, to: catalogConflictURL)

        let probeConflicted = try E2EProbeUtil.unwrap(
            TroveLibraryHandle.probeLibrary(path: userRoot.path, stateDir: isolatedState.path),
            "probeLibrary with catalog conflict failed"
        )
        try E2EProbeUtil.expect(
            probeConflicted.hasSyncConflict
                && probeConflicted.conflictFiles == ["catalog 2.sqlite"],
            "expected ONLY catalog 2.sqlite conflict, got has=\(probeConflicted.hasSyncConflict) files=\(probeConflicted.conflictFiles)"
        )

        let conflictedLib = try E2EProbeUtil.unwrap(
            TroveLibraryHandle.openInPlace(rootDir: userRoot.path, stateDir: isolatedState.path),
            "openInPlace under catalog conflict failed: \(TroveLibraryHandle.lastError()?.displayText ?? "nil")"
        )
        let insp = try E2EProbeUtil.unwrap(conflictedLib.inspectSyncConflicts(), "inspectSyncConflicts failed")
        try E2EProbeUtil.expect(
            insp.hasConflict && insp.conflictFiles == ["catalog 2.sqlite"],
            "inspectSyncConflicts leaked user root or missed catalog conflict: \(insp.conflictFiles)"
        )

        let (resolved, resolveErr) = conflictedLib.resolveSyncConflicts(strategy: "keep_primary")
        let resRep = try E2EProbeUtil.unwrap(resolved, "resolveSyncConflicts failed: \(resolveErr ?? "nil")")
        try E2EProbeUtil.expect(
            resRep.remainingConflicts.isEmpty
                && !fm.fileExists(atPath: catalogConflictURL.path),
            "catalog 2.sqlite was not archived cleanly: remaining=\(resRep.remainingConflicts)"
        )

        let afterA = try Data(contentsOf: userConflictA)
        let afterB = try Data(contentsOf: userConflictB)
        try E2EProbeUtil.expect(
            afterA == bytesA && afterB == bytesB,
            "In-Place conflict resolution MUST NEVER move, modify, or delete user files on disk"
        )

        return ProbeCaseOutcome(
            detail: "In-Place conflict boundary PASS: user *conflicted copy* stayed writable (0 false locks), real STATE_DIR catalog 2.sqlite archived, user disk 100% untouched",
            metrics: [
                "archived_conflicts": resRep.archivedFiles.count,
                "remaining_conflicts": resRep.remainingConflicts.count,
            ]
        )
    }
}

// MARK: - 2. Compound Reconcile: stacks.lead_asset_id Survival, v2/v3 Subtables & Suppression

@MainActor
private func runV095CompoundReconcileLeadStackAndSubtables(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "v095", name: "v095_compound_reconcile_lead_stack_and_subtables") {
        let caseDir = try E2EProbeUtil.makeTempDir("v095_compound_reconcile", under: tempRoot)
        let libURL = try E2EProbeUtil.makeTempManagedLib(under: caseDir, name: "CompoundReconcile")
        let dbPath = libURL.appendingPathComponent("catalog.sqlite").path
        let mediaDir = libURL.appendingPathComponent("media/shoot", isDirectory: true)
        try FileManager.default.createDirectory(at: mediaDir, withIntermediateDirectories: true)

        // Create physical files for RAW+JPG pairs and auxiliary stack siblings
        let fileNames = [
            "IMG_0001.cr3", "IMG_0001.jpg", "OTHER_1.jpg",
            "IMG_0002.cr3", "IMG_0002.jpg", "OTHER_2.jpg", "OTHER_3.jpg",
        ]
        for fname in fileNames {
            let u = mediaDir.appendingPathComponent(fname)
            if fname.hasSuffix(".jpg") {
                try E2EProbeUtil.expect(
                    E2EProbeUtil.writeSyntheticImage(to: u, width: 64, height: 48, r: 90, g: 140, b: 200, type: .jpeg),
                    "failed to write \(fname)"
                )
            } else {
                try Data("SYNTHETIC_CR3_RAW_BYTES_\(fname)".utf8).write(to: u, options: .atomic)
            }
        }

        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let nowNs = nowMs * 1_000_000

        // Seed 7 assets, 3 stacks (Case A: JPG1 leads ST_LEAD; Case B: RAW2 leads ST_RAW2 & JPG2 leads ST_CONFLICT),
        // and populate all 5 v2/v3 child tables on secondary JPG1 to verify zero ON DELETE CASCADE loss.
        let seedSQL = """
        BEGIN IMMEDIATE;
        INSERT INTO assets (id, root_id, rel_path, name, ext, width, height, size_bytes, btime_ms, mtime_ms, file_mtime_ns)
        VALUES
          ('RAW1',   'managed', 'shoot/IMG_0001.cr3', 'IMG_0001', 'cr3', 4000, 3000, 2048, \(nowMs), \(nowMs), \(nowNs)),
          ('JPG1',   'managed', 'shoot/IMG_0001.jpg', 'IMG_0001', 'jpg', 4000, 3000, 1024, \(nowMs), \(nowMs), \(nowNs)),
          ('OTHER1', 'managed', 'shoot/OTHER_1.jpg',  'OTHER_1',  'jpg', 1200,  800,  512, \(nowMs), \(nowMs), \(nowNs)),
          ('RAW2',   'managed', 'shoot/IMG_0002.cr3', 'IMG_0002', 'cr3', 4000, 3000, 2048, \(nowMs), \(nowMs), \(nowNs)),
          ('JPG2',   'managed', 'shoot/IMG_0002.jpg', 'IMG_0002', 'jpg', 4000, 3000, 1024, \(nowMs), \(nowMs), \(nowNs)),
          ('OTHER2', 'managed', 'shoot/OTHER_2.jpg',  'OTHER_2',  'jpg', 1200,  800,  512, \(nowMs), \(nowMs), \(nowNs)),
          ('OTHER3', 'managed', 'shoot/OTHER_3.jpg',  'OTHER_3',  'jpg', 1200,  800,  512, \(nowMs), \(nowMs), \(nowNs));
        INSERT INTO stacks (id, name, lead_asset_id, created_at_ms) VALUES
          ('ST_LEAD',     'LeadStack', 'JPG1', \(nowMs)),
          ('ST_RAW2',     'Raw2Stack', 'RAW2', \(nowMs)),
          ('ST_CONFLICT', 'Jpg2Stack', 'JPG2', \(nowMs));
        INSERT INTO stack_members (stack_id, asset_id, position) VALUES
          ('ST_LEAD',     'JPG1',   0),
          ('ST_LEAD',     'OTHER1', 1),
          ('ST_RAW2',     'RAW2',   0),
          ('ST_RAW2',     'OTHER3', 1),
          ('ST_CONFLICT', 'JPG2',   0),
          ('ST_CONFLICT', 'OTHER2', 1);
        INSERT INTO asset_quality (asset_id, aesthetic_score, is_utility, blur_score, eyes_closed, sharp_score, updated_at_ms)
        VALUES ('JPG1', 0.91, 0, 0.12, 0, 0.88, \(nowMs));
        INSERT INTO asset_ai_enrichment (asset_id, caption, style, lighting, mood, shadow_tags_json, model_id, updated_at_ms)
        VALUES ('JPG1', 'golden coastline', 'editorial', 'backlit', 'serene', '["coast"]', 'vlm-test', \(nowMs));
        INSERT INTO audio_waveforms (asset_id, peaks, sample_rate, bitrate_kbps, bpm, updated_at_ms)
        VALUES ('JPG1', X'0A141E28', 48000, 320, 120.0, \(nowMs));
        INSERT INTO video_keyframes (asset_id, frame_idx, ts_sec, thumb_rel_path, extra_json)
        VALUES ('JPG1', 0, 0.5, 'kf0.jpg', NULL), ('JPG1', 1, 1.5, 'kf1.jpg', NULL);
        INSERT INTO asset_text_content (asset_id, source_kind, chunk_index, ts_start_sec, ts_end_sec, lang, text, updated_at_ms)
        VALUES ('JPG1', 'transcript', 0, 0.0, 2.0, 'en', 'live photo speech', \(nowMs));
        COMMIT;
        """
        try E2EProbeUtil.expect(E2EProbeUtil.sqliteExec(dbPath: dbPath, sql: seedSQL), "failed to seed compound/stack fixture")

        let lib = try E2EProbeUtil.unwrap(TroveLibraryHandle(path: libURL.path, cacheDir: nil), "failed to open managed lib")

        // 1. Dry-run preview of post-hoc managed `compound.reconcile`
        let dryData = try E2EProbeUtil.unwrap(
            lib.runActionOK(name: "compound.reconcile", params: [:], dryRun: true),
            "compound.reconcile dry_run failed"
        )
        let previewBundles = FFIJSON.int(dryData, "bundlesFormed", "bundles_formed") ?? 0
        try E2EProbeUtil.expect(previewBundles == 2, "expected dry_run bundlesFormed==2, got \(previewBundles) (\(dryData))")

        // 2. Apply post-hoc managed `compound.reconcile`
        let applyData = try E2EProbeUtil.unwrap(
            lib.runActionOK(name: "compound.reconcile", params: [:], dryRun: false),
            "compound.reconcile apply failed"
        )
        let bundlesFormed = FFIJSON.int(applyData, "bundlesFormed", "bundles_formed") ?? 0
        let membersAbsorbed = FFIJSON.int(applyData, "membersAbsorbed", "members_absorbed") ?? 0
        try E2EProbeUtil.expect(
            bundlesFormed == 2 && membersAbsorbed == 2,
            "expected bundlesFormed=2 membersAbsorbed=2, got \(bundlesFormed)/\(membersAbsorbed)"
        )

        // 3. Verify Case A (ST_LEAD survived & migrated lead_asset_id -> RAW1) & Case B (ST_CONFLICT promoted OTHER2)
        let leadA = E2EProbeUtil.sqliteScalarString(dbPath: dbPath, sql: "SELECT lead_asset_id FROM stacks WHERE id = 'ST_LEAD';")
        let leadB = E2EProbeUtil.sqliteScalarString(dbPath: dbPath, sql: "SELECT lead_asset_id FROM stacks WHERE id = 'ST_CONFLICT';")
        let leadR2 = E2EProbeUtil.sqliteScalarString(dbPath: dbPath, sql: "SELECT lead_asset_id FROM stacks WHERE id = 'ST_RAW2';")
        let membersA = v095SQLiteStringColumn(dbPath: dbPath, sql: "SELECT asset_id FROM stack_members WHERE stack_id = 'ST_LEAD' ORDER BY asset_id;")
        try E2EProbeUtil.expect(
            leadA == "RAW1" && membersA == ["OTHER1", "RAW1"] && leadB == "OTHER2" && leadR2 == "RAW2",
            "stack lead survival mismatch: leadA=\(leadA ?? "nil") membersA=\(membersA) leadB=\(leadB ?? "nil") leadR2=\(leadR2 ?? "nil")"
        )

        // 4. Verify all 5 v2/v3 child tables migrated from JPG1 onto primary RAW1
        let aeScore = E2EProbeUtil.sqliteScalarDouble(dbPath: dbPath, sql: "SELECT aesthetic_score FROM asset_quality WHERE asset_id = 'RAW1';") ?? 0
        let vlmCaption = E2EProbeUtil.sqliteScalarString(dbPath: dbPath, sql: "SELECT caption FROM asset_ai_enrichment WHERE asset_id = 'RAW1';")
        let wfCount = E2EProbeUtil.sqliteScalarInt64(dbPath: dbPath, sql: "SELECT COUNT(*) FROM audio_waveforms WHERE asset_id = 'RAW1';") ?? 0
        let kfCount = E2EProbeUtil.sqliteScalarInt64(dbPath: dbPath, sql: "SELECT COUNT(*) FROM video_keyframes WHERE asset_id = 'RAW1';") ?? 0
        let txtCount = E2EProbeUtil.sqliteScalarInt64(dbPath: dbPath, sql: "SELECT COUNT(*) FROM asset_text_content WHERE asset_id = 'RAW1';") ?? 0
        try E2EProbeUtil.expect(
            abs(aeScore - 0.91) < 1e-4 && vlmCaption == "golden coastline" && wfCount == 1 && kfCount == 2 && txtCount == 1,
            "v2/v3 child tables lost during compound merge: ae=\(aeScore) cap=\(vlmCaption ?? "nil") wf=\(wfCount) kf=\(kfCount) txt=\(txtCount)"
        )

        // 5. Dissolve RAW1 bundle -> re-run compound.reconcile MUST respect bundle_suppressions (0 formed)
        let disRes = lib.dissolveCompound(id: "RAW1", journalDir: nil)
        try E2EProbeUtil.expect(FFIJSON.isSuccess(disRes), "compound.dissolve(RAW1) failed: \(String(describing: disRes))")
        let rerunData = try E2EProbeUtil.unwrap(
            lib.runActionOK(name: "compound.reconcile", params: [:], dryRun: false),
            "post-dissolve compound.reconcile failed"
        )
        let rerunBundles = FFIJSON.int(rerunData, "bundlesFormed", "bundles_formed") ?? -1
        try E2EProbeUtil.expect(rerunBundles == 0, "bundle_suppressions not respected after dissolve: bundlesFormed=\(rerunBundles)")

        return ProbeCaseOutcome(
            detail: "Compound reconcile PASS: ST_LEAD->RAW1 & ST_CONFLICT->OTHER2 survived CASCADE, 5/5 v2/v3 child tables preserved, post-dissolve suppression=0",
            metrics: [
                "bundles_formed": bundlesFormed,
                "members_absorbed": membersAbsorbed,
                "rerun_bundles": rerunBundles,
            ]
        )
    }
}

// MARK: - 3. `.trovepack` Subset Privacy Pruning (Zero `vault_folders` / Private Metadata Leakage)

@MainActor
private func runV095TrovePackSubsetPrivacyPruning(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "v095", name: "v095_trovepack_subset_privacy_pruning") {
        let cliBin = try E2EProbeUtil.unwrap(
            v095LocateTroveCliBinary(),
            "trove CLI binary not found in trove-rs/target/{release,debug} or dist/TroveNative.app/Contents/MacOS/trove"
        )

        let caseDir = try E2EProbeUtil.makeTempDir("v095_trovepack_privacy", under: tempRoot)
        let srcLibURL = try E2EProbeUtil.makeTempManagedLib(under: caseDir, name: "PackSource")
        let packURL = caseDir.appendingPathComponent("PublicSubset.trovepack")
        let unpackedLibURL = caseDir.appendingPathComponent("UnpackedSubset.trovelib")
        let importHostURL = try E2EProbeUtil.makeTempManagedLib(under: caseDir, name: "ImportHost")

        let imgPub1 = caseDir.appendingPathComponent("pub1.png")
        let imgPub2 = caseDir.appendingPathComponent("pub2.png")
        let imgSec = caseDir.appendingPathComponent("secret.png")
        try E2EProbeUtil.expect(
            E2EProbeUtil.writeSyntheticImage(to: imgPub1, width: 64, height: 64, r: 40, g: 180, b: 120, type: .png)
                && E2EProbeUtil.writeSyntheticImage(to: imgPub2, width: 64, height: 64, r: 60, g: 120, b: 220, type: .png)
                && E2EProbeUtil.writeSyntheticImage(to: imgSec, width: 64, height: 64, r: 220, g: 40, b: 60, type: .png),
            "failed to create synthetic images"
        )

        let (appState, lib) = try await E2EProbeUtil.openManagedAppState(at: srcLibURL)
        defer {
            appState.ingestManager.shutdown()
            appState.libraryWatcher?.stop()
        }

        let fParent = try E2EProbeUtil.unwrap(E2EProbeUtil.createFolder(name: "ClientWork", in: appState), "create F_PARENT failed")
        let fPub = try E2EProbeUtil.unwrap(E2EProbeUtil.createFolder(name: "Deliverables", parentId: fParent, in: appState), "create F_PUB failed")
        let fVault = try E2EProbeUtil.unwrap(E2EProbeUtil.createFolder(name: "PrivateVault", in: appState), "create F_VAULT failed")

        let pubIds = E2EProbeUtil.importFiles([imgPub1.path, imgPub2.path], into: appState, folderId: fPub, tags: ["public_tag"])
        let secIds = E2EProbeUtil.importFiles([imgSec.path], into: appState, folderId: fVault, tags: ["ultra_secret_tag"])
        try E2EProbeUtil.expect(pubIds.count == 2 && secIds.count == 1, "import counts mismatch pub=\(pubIds.count) sec=\(secIds.count)")
        let pub1 = pubIds[0]
        let sec1 = secIds[0]

        // Persist vault_folders & mixed public/private workflow_kv + smart folder
        let vfRes = lib.workflowMutate(op: "vault_folders.set", payload: ["folderIds": [fVault]])
        try E2EProbeUtil.expect(FFIJSON.isSuccess(vfRes), "vault_folders.set failed")
        _ = lib.createSmartFolder(name: "PrivateSmartFolder", conditions: [], journalDir: nil)
        lib.checkpoint(truncate: true)

        let srcDb = srcLibURL.appendingPathComponent("catalog.sqlite").path
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let kvSeed = """
        INSERT OR REPLACE INTO workflow_kv (section, key, value_json, updated_at_ms) VALUES
          ('collected_source_urls', 'default', '{"https://secret.local":"\(sec1)"}', \(nowMs)),
          ('shelf', 'default', '["\(sec1)"]', \(nowMs)),
          ('video_bookmarks', '\(pub1)', '[{"t":1.5}]', \(nowMs)),
          ('video_bookmarks', '\(sec1)', '[{"t":9.9}]', \(nowMs)),
          ('watch_stats', '\(pub1)', '{"count":2}', \(nowMs));
        """
        try E2EProbeUtil.expect(E2EProbeUtil.sqliteExec(dbPath: srcDb, sql: kvSeed), "failed to seed workflow_kv privacy fixtures")

        // Export ONLY the public folder subset via `trove pack --folder <fPub>`
        let packOut = v095RunSubprocess(
            executable: cliBin,
            arguments: ["pack", "--from", srcLibURL.path, "--to", packURL.path, "--folder", fPub, "--json"]
        )
        let packJSON = v095ParseJSONDict(packOut.stdout)
        try E2EProbeUtil.expect(
            packOut.exitCode == 0 && FileManager.default.fileExists(atPath: packURL.path) && (packJSON?["subset"] as? Bool) == true,
            "trove pack --folder failed: exit=\(packOut.exitCode) stdout=\(packOut.stdout) stderr=\(packOut.stderr)"
        )

        // Unpack via Swift -> FFI zero-slot `"pack.import"` into standalone .trovelib
        let hostLib = try E2EProbeUtil.unwrap(TroveLibraryHandle(path: importHostURL.path, cacheDir: nil), "open ImportHost failed")
        let unpackRes = hostLib.importAssetPack(path: packURL.path, merge: false, dstPath: unpackedLibURL.path, dryRun: false)
        try E2EProbeUtil.expect(
            FFIJSON.isSuccess(unpackRes),
            "pack.import unpack failed: \(String(describing: unpackRes))"
        )

        let unpackedDb = unpackedLibURL.appendingPathComponent("catalog.sqlite").path
        try E2EProbeUtil.expect(E2EProbeUtil.sqliteIntegrityCheckOk(dbPath: unpackedDb), "unpacked DB failed integrity_check")

        let unpackedAssets = Set(v095SQLiteStringColumn(dbPath: unpackedDb, sql: "SELECT id FROM assets;"))
        let unpackedFolders = Set(v095SQLiteStringColumn(dbPath: unpackedDb, sql: "SELECT id FROM folders;"))
        let unpackedTags = Set(v095SQLiteStringColumn(dbPath: unpackedDb, sql: "SELECT name_lower FROM tags;"))
        let unpackedKvPairs = v095SQLiteStringColumn(
            dbPath: unpackedDb,
            sql: "SELECT section || ':' || key FROM workflow_kv ORDER BY section, key;"
        )
        let undoCount = E2EProbeUtil.sqliteScalarInt64(dbPath: unpackedDb, sql: "SELECT COUNT(*) FROM undo_log;") ?? -1
        let sfCount = E2EProbeUtil.sqliteScalarInt64(dbPath: unpackedDb, sql: "SELECT COUNT(*) FROM smart_folders;") ?? -1

        let passed = unpackedAssets == Set(pubIds)
            && !unpackedAssets.contains(sec1)
            && unpackedFolders == Set([fParent, fPub])
            && !unpackedFolders.contains(fVault)
            && unpackedTags == Set(["public_tag"])
            && unpackedKvPairs == ["video_bookmarks:\(pub1)", "watch_stats:\(pub1)"]
            && undoCount == 0
            && sfCount == 0

        return ProbeCaseOutcome(
            passed: passed,
            detail: passed
                ? ".trovepack subset pruning PASS: assets=2 (0 secret), folders=2 (0 vault), workflow_kv strictly allowlisted (0 vault_folders/shelf/urls), undo=0, smart_folders=0"
                : "assets=\(unpackedAssets) folders=\(unpackedFolders) tags=\(unpackedTags) kv=\(unpackedKvPairs) undo=\(undoCount) sf=\(sfCount)",
            metrics: [
                "unpacked_assets": unpackedAssets.count,
                "unpacked_folders": unpackedFolders.count,
                "kv_rows": unpackedKvPairs.count,
            ]
        )
    }
}

// MARK: - 4. CAS SHA-256 Dedup + APFS Revisions (In-Place Reject) + #78 card_meta_slab Bits 7..=10

@MainActor
private func runV095CasDedupApfsRevisionsAndSlabBits7To10(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "v095", name: "v095_cas_dedup_apfs_revisions_and_slab_bits7_10") {
        let caseDir = try E2EProbeUtil.makeTempDir("v095_cas_rev_slab", under: tempRoot)
        let libURL = try E2EProbeUtil.makeTempManagedLib(under: caseDir, name: "CasRevSlab")
        let inPlaceDir = try E2EProbeUtil.makeTempDir("InPlaceNoRev", under: caseDir)
        let isolatedState = try E2EProbeUtil.makeTempDir("state", under: caseDir)

        // Create 2 byte-identical PNGs (>1024 bytes) for O(1) CAS SHA-256 dedup + 1 distinct plain PNG
        let dupA = caseDir.appendingPathComponent("dup_a.png")
        let dupB = caseDir.appendingPathComponent("dup_b.png")
        let plainFile = caseDir.appendingPathComponent("plain.png")
        let imgData = try E2EProbeUtil.unwrap(
            E2EProbeUtil.encodeImageData(width: 96, height: 96, r: 30, g: 160, b: 230, type: .png),
            "encodeImageData failed"
        )
        // Pad PNG trailing bytes identically so payload is deterministic and >= 2048 B
        var paddedA = imgData
        paddedA.append(Data(repeating: 0x42, count: 2048))
        try paddedA.write(to: dupA, options: .atomic)
        try paddedA.write(to: dupB, options: .atomic)
        try E2EProbeUtil.expect(
            E2EProbeUtil.writeSyntheticImage(to: plainFile, width: 64, height: 64, r: 210, g: 90, b: 40, type: .png),
            "failed to write plain image"
        )

        let (appState, lib) = try await E2EProbeUtil.openManagedAppState(at: libURL)
        defer {
            appState.ingestManager.shutdown()
            appState.libraryWatcher?.stop()
        }

        let imported = E2EProbeUtil.importFiles([dupA.path, dupB.path, plainFile.path], into: appState)
        try E2EProbeUtil.expect(imported.count == 3, "expected 3 imported items, got \(imported.count)")
        let heroId = imported[0]
        let dupId = imported[1]
        let plainId = imported[2]

        // 4a. CAS O(1) SHA-256 exact dedup (0 disk re-hashing) + bit-rot verify_sha256 health check
        let dupRaw = try E2EProbeUtil.unwrap(
            lib.runActionOK(name: "dup.find", params: ["mode": "exact", "min_size": 1]),
            "dup.find exact failed"
        )
        let dupGroups = FFIJSON.dictArray(dupRaw, "groups") ?? []
        let hashedCount = FFIJSON.int(dupRaw, "hashed") ?? -1
        let casIndexed = FFIJSON.int(dupRaw, "cas_indexed", "casIndexed") ?? 0
        let firstSha256 = dupGroups.first.flatMap { FFIJSON.nonEmptyStr($0, "sha256") }
        try E2EProbeUtil.expect(
            dupGroups.count == 1 && hashedCount == 0 && casIndexed >= 2 && (firstSha256?.count == 64),
            "CAS O(1) dedup mismatch: groups=\(dupGroups.count) hashed=\(hashedCount) casIndexed=\(casIndexed) sha256=\(firstSha256 ?? "nil")"
        )

        let healthData = try E2EProbeUtil.unwrap(
            lib.runActionOK(name: "library.health_check", params: ["verify_sha256": true]),
            "library.health_check(verify_sha256: true) failed"
        )
        let bitRot = FFIJSON.dict(healthData, "bit_rot", "bitRot")
        let corrupted = bitRot.flatMap { FFIJSON.dictArray($0, "corrupted") }?.count ?? -1
        try E2EProbeUtil.expect(corrupted == 0, "bit-rot check expected 0 corrupted, got \(corrupted) (\(String(describing: bitRot)))")

        // Seed C2PA domain_meta on heroId and reload so bit 10 (`c2pa`) populates sparse RAM slab
        let dbPath = libURL.appendingPathComponent("catalog.sqlite").path
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let c2paJSON = """
        {"hasC2pa":true,"c2pa":{"issuer":"Trove Verify CA","digitalSourceType":"camera","claimGenerator":"TroveTest/0.9.5","actions":["c2pa.captured"],"signedAt":"2026-12-06T12:00:00Z","verifiedChain":true}}
        """
        try E2EProbeUtil.expect(
            E2EProbeUtil.sqliteExecBatch(
                dbPath: dbPath,
                statements: [(
                    sql: "INSERT OR REPLACE INTO asset_domain_meta (asset_id, meta_json, updated_at_ms) VALUES (?1, ?2, ?3);",
                    bindings: [.text(heroId), .text(c2paJSON), .int64(nowMs)]
                )]
            ),
            "failed to seed C2PA domain meta"
        )
        lib.reload()

        // Upsert quality (bit 7) + AI enrichment (bit 8)
        let qCount = lib.batchUpsertAssetQuality([
            AssetQualityUpsertInput(assetId: heroId, aestheticScore: 0.93, isUtility: false, blurScore: 0.04, eyesClosed: false, sharpScore: 0.91),
        ])
        let aiCount = lib.batchUpsertAIEnrichment([
            AssetAIEnrichmentUpsertInput(assetId: heroId, caption: "Studio neon keylight", style: "editorial", lighting: "rim", mood: "crisp", shadowTags: ["neon"], modelId: "qwen2.5-vl"),
        ])
        try E2EProbeUtil.expect(qCount == 1 && aiCount == 1, "batch quality/AI upsert failed: q=\(String(describing: qCount)) ai=\(String(describing: aiCount))")

        let idxMap = v095ItemIndexMap(lib)
        let heroIdx = try E2EProbeUtil.unwrap(idxMap[heroId], "missing heroIdx")
        let plainIdx = try E2EProbeUtil.unwrap(idxMap[plainId], "missing plainIdx")

        // 4b. APFS Revision chain: create -> list -> mutate live file -> restore (pre_restore backup) -> delete
        let origPath = try E2EProbeUtil.unwrap(lib.originalPath(itemIdx: heroIdx), "missing hero originalPath")
        let origURL = URL(fileURLWithPath: origPath)
        let v1Bytes = try Data(contentsOf: origURL)

        let rev1 = try E2EProbeUtil.unwrap(
            lib.createRevision(assetId: heroId, label: "Master V1", source: .manual),
            "createRevision failed: \(TroveLibraryHandle.lastError()?.displayText ?? "nil")"
        )
        try E2EProbeUtil.expect(rev1.revNum == 1 && (rev1.sha256Hex?.count == 64), "invalid rev1: \(rev1)")

        let revList1 = try E2EProbeUtil.unwrap(lib.listRevisions(assetId: heroId), "listRevisions failed")
        try E2EProbeUtil.expect(revList1.count == 1 && revList1[0].memberId == rev1.memberId, "listRevisions mismatch: \(revList1)")

        // Live #78 bit 9 must immediately show rev=1 with zero reload!
        let slabAfterRev1 = lib.itemsCardExtendedMetaSlab(itemIndices: [plainIdx, heroIdx], fieldsMask: CardMetaSlabMask.revLinks)
        try E2EProbeUtil.expect(slabAfterRev1[0] == nil && slabAfterRev1[1]?.revisionCount == 1, "bit 9 after create mismatch: \(slabAfterRev1)")

        // Mutate live media file on disk to V2 bytes, then restore V1 with backupCurrent=true
        let v2Bytes = Data("MUTATED_HERO_V2_BYTES_095".utf8)
        try v2Bytes.write(to: origURL, options: .atomic)
        let restored = try E2EProbeUtil.unwrap(
            lib.restoreRevision(assetId: heroId, memberId: rev1.memberId, backupCurrent: true),
            "restoreRevision failed"
        )
        let backupId = try E2EProbeUtil.unwrap(restored.backupMemberId, "restoreRevision missing backupMemberId")
        let restoredBytes = try Data(contentsOf: origURL)
        try E2EProbeUtil.expect(
            restored.restoredMemberId == rev1.memberId && restoredBytes == v1Bytes,
            "restoreRevision did not restore exact v1 bytes"
        )

        let slabAfterRestore = lib.itemsCardExtendedMetaSlab(itemIndices: [heroIdx], fieldsMask: CardMetaSlabMask.revLinks)
        try E2EProbeUtil.expect(slabAfterRestore[0]?.revisionCount == 2, "bit 9 after restore expected rev=2, got \(String(describing: slabAfterRestore[0]?.revisionCount))")

        let deleted = try E2EProbeUtil.unwrap(lib.deleteRevision(assetId: heroId, memberId: backupId), "deleteRevision failed")
        try E2EProbeUtil.expect(deleted.deletedMemberId == backupId, "deleteRevision returned wrong memberId")

        // Full sparse RAM mask 0x780 (bits 7..=10): plain card MUST be 0-byte (nil); hero card MUST carry all 4 bits!
        let fullSparse = lib.itemsCardExtendedMetaSlab(itemIndices: [plainIdx, heroIdx], fieldsMask: CardMetaSlabMask.sparseRAMMask)
        let heroExt = try E2EProbeUtil.unwrap(fullSparse[1], "hero missing full sparse RAM meta")
        let c2paFull = lib.getC2PA(assetId: heroId)
        try E2EProbeUtil.expect(
            fullSparse[0] == nil
                && abs((heroExt.quality?.aestheticScore ?? 0) - 0.93) < 1e-4
                && heroExt.aiEnrichment?.style == "editorial"
                && heroExt.revisionCount == 1
                && heroExt.c2pa?.digitalSourceType == .camera
                && c2paFull?.hasC2PA == true && c2paFull?.issuer == "Trove Verify CA",
            "bits 7..=10 slab mismatch: plainNil=\(fullSparse[0] == nil) hero=\(heroExt) c2pa=\(String(describing: c2paFull))"
        )

        // 4c. In-Place fail-closed check: revision.create MUST refuse and leave user disk 100% clean
        let ipImg = inPlaceDir.appendingPathComponent("user_original.png")
        try E2EProbeUtil.expect(
            E2EProbeUtil.writeSyntheticImage(to: ipImg, width: 48, height: 48, r: 80, g: 120, b: 160, type: .png),
            "failed to create In-Place test image"
        )
        let ipDiskBefore = try Data(contentsOf: ipImg)
        let ipLib = try E2EProbeUtil.unwrap(
            TroveLibraryHandle.openInPlace(rootDir: inPlaceDir.path, stateDir: isolatedState.path),
            "openInPlace failed"
        )
        _ = ipLib.reconcilePaths([], fullScan: true)
        let ipAssetId = try E2EProbeUtil.unwrap(ipLib.itemId(itemIdx: 0), "missing In-Place assetId")
        let ipRevAttempt = ipLib.createRevision(assetId: ipAssetId, label: "ShouldRefuse", source: .manual)
        let ipDiskAfter = try Data(contentsOf: ipImg)
        let ipEntries = try FileManager.default.contentsOfDirectory(atPath: inPlaceDir.path)
        try E2EProbeUtil.expect(
            ipRevAttempt == nil && ipDiskAfter == ipDiskBefore && ipEntries == ["user_original.png"],
            "In-Place revision.create MUST fail closed without polluting user disk: attempt=\(String(describing: ipRevAttempt)) entries=\(ipEntries)"
        )

        return ProbeCaseOutcome(
            detail: "CAS O(1) dedup (hashed=0, dupId=\(dupId)), APFS revision chain (create/list/restore/delete + In-Place reject), and #78 bits 7..=10 sparse slab PASS",
            metrics: [
                "cas_indexed": casIndexed,
                "dup_hashed_disk": hashedCount,
                "rev_after_delete": Int(heroExt.revisionCount ?? 0),
            ]
        )
    }
}

// MARK: - 5. Batch AI/Quality/Text + Conditions/DSL v3/Bilingual Dates + AIGC Lineage + VecIndex OP_DELETE & 3 Modes

@MainActor
private func runV095BatchAIDslV3ConditionsAigcAndVecModes(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "v095", name: "v095_batch_ai_dsl_v3_conditions_aigc_and_vec_modes") {
        let caseDir = try E2EProbeUtil.makeTempDir("v095_ai_dsl_vec", under: tempRoot)
        let libURL = try E2EProbeUtil.makeTempManagedLib(under: caseDir, name: "Wave2AIDsl")
        let vecDir = try E2EProbeUtil.makeTempDir("vec_index", under: caseDir)

        let heroImg = caseDir.appendingPathComponent("hero_today.png")
        let blurImg = caseDir.appendingPathComponent("blur_yesterday.png")
        let oldImg = caseDir.appendingPathComponent("archive_old.png")
        let modelFile = caseDir.appendingPathComponent("flux_dev.safetensors")
        try E2EProbeUtil.expect(
            E2EProbeUtil.writeSyntheticImage(to: heroImg, width: 80, height: 60, r: 50, g: 190, b: 240, type: .png)
                && E2EProbeUtil.writeSyntheticImage(to: blurImg, width: 80, height: 60, r: 220, g: 80, b: 70, type: .png)
                && E2EProbeUtil.writeSyntheticImage(to: oldImg, width: 80, height: 60, r: 110, g: 110, b: 110, type: .png),
            "failed to create synthetic images"
        )
        try Data("SAFETENSORS_WEIGHTS_STUB".utf8).write(to: modelFile, options: .atomic)

        let (appState, lib) = try await E2EProbeUtil.openManagedAppState(at: libURL)
        defer {
            appState.ingestManager.shutdown()
            appState.libraryWatcher?.stop()
        }

        let ids = E2EProbeUtil.importFiles([heroImg.path, blurImg.path, oldImg.path, modelFile.path], into: appState)
        try E2EProbeUtil.expect(ids.count == 4, "expected 4 imported assets, got \(ids.count)")
        let heroId = ids[0]
        let blurId = ids[1]
        let oldId = ids[2]
        let modelId = ids[3]

        // Seed deterministic timestamps (today / yesterday / 60 days ago), AIGC model ref, and C2PA claims
        let nowSec = Date().timeIntervalSince1970
        let todayMs = Int64(nowSec * 1000)
        let yesterdayMs = Int64((nowSec - 86_400.0) * 1000)
        let oldMs = Int64((nowSec - 60.0 * 86_400.0) * 1000)
        let dbPath = libURL.appendingPathComponent("catalog.sqlite").path

        let c2paCam = #"{"hasC2pa":true,"c2pa":{"issuer":"Sony Corporation","digitalSourceType":"camera","actions":["c2pa.captured"],"verifiedChain":true}}"#
        let c2paAi = #"{"hasC2pa":true,"c2pa":{"issuer":"Midjourney","digitalSourceType":"ai_generated","actions":["c2pa.created"],"verifiedChain":true}}"#

        try E2EProbeUtil.expect(
            E2EProbeUtil.sqliteExecBatch(
                dbPath: dbPath,
                statements: [
                    (sql: "UPDATE assets SET btime_ms = ?1, mtime_ms = ?1 WHERE id = ?2;", bindings: [.int64(todayMs), .text(heroId)]),
                    (sql: "UPDATE assets SET btime_ms = ?1, mtime_ms = ?1 WHERE id = ?2;", bindings: [.int64(yesterdayMs), .text(blurId)]),
                    (sql: "UPDATE assets SET btime_ms = ?1, mtime_ms = ?1 WHERE id = ?2;", bindings: [.int64(oldMs), .text(oldId)]),
                    (sql: "UPDATE assets SET btime_ms = ?1, mtime_ms = ?1 WHERE id = ?2;", bindings: [.int64(oldMs), .text(modelId)]),
                    (sql: "INSERT OR REPLACE INTO asset_ai_meta (asset_id, generator, prompt, negative_prompt, model_name) VALUES (?1, 'ComfyUI', 'neon cyberpunk portrait', '', 'flux_dev.safetensors');", bindings: [.text(heroId)]),
                    (sql: "INSERT OR REPLACE INTO asset_domain_meta (asset_id, meta_json, updated_at_ms) VALUES (?1, ?2, ?3);", bindings: [.text(heroId), .text(c2paCam), .int64(todayMs)]),
                    (sql: "INSERT OR REPLACE INTO asset_domain_meta (asset_id, meta_json, updated_at_ms) VALUES (?1, ?2, ?3);", bindings: [.text(blurId), .text(c2paAi), .int64(todayMs)]),
                ]
            ),
            "failed to seed dates / AI meta / C2PA"
        )
        lib.reload()

        // 5a. Batch quality + VLM enrichment + timecoded text chunks
        let qUpserted = lib.batchUpsertAssetQuality([
            AssetQualityUpsertInput(assetId: heroId, aestheticScore: 0.92, isUtility: false, blurScore: 0.06, eyesClosed: false, sharpScore: 0.89),
            AssetQualityUpsertInput(assetId: blurId, aestheticScore: 0.24, isUtility: true, blurScore: 0.85, eyesClosed: true, sharpScore: 0.15),
        ])
        let longCap = String(repeating: "霓虹赛博朋克人像摄影", count: 16) // 160 chars -> truncated to 120 in #78 slab
        let aiUpserted = lib.batchUpsertAIEnrichment([
            AssetAIEnrichmentUpsertInput(assetId: heroId, caption: longCap, style: "cyberpunk", lighting: "volumetric", mood: "dramatic", shadowTags: ["portrait", "neon"], modelId: "qwen2.5-vl"),
        ])
        let txtWritten = lib.replaceAssetTextChunks(
            assetId: heroId,
            sourceKind: .transcript,
            lang: "zh-Hans",
            chunks: [
                AssetTextChunkInput(chunkIndex: 0, tsStartSec: 1.25, tsEndSec: 4.5, text: "霓虹光影开场镜头"),
                AssetTextChunkInput(chunkIndex: 1, tsStartSec: 4.5, tsEndSec: 9.0, text: "赛博城市转场对白"),
            ]
        )
        let txtFetch = lib.workflowGet(section: "asset_text:\(heroId)")
        let fetchedChunks = (txtFetch?["data"] as? [String: Any]).flatMap { FFIJSON.dictArray($0, "chunks") } ?? []
        try E2EProbeUtil.expect(
            qUpserted == 2 && aiUpserted == 1 && txtWritten == 2 && fetchedChunks.count == 2,
            "batch quality/AI/text persistence failed: q=\(String(describing: qUpserted)) ai=\(String(describing: aiUpserted)) txt=\(String(describing: txtWritten)) fetched=\(fetchedChunks.count)"
        )

        // Verify #78 bit 8 caption truncation <= 120 Unicode chars
        let idxMap = v095ItemIndexMap(lib)
        let heroIdx = try E2EProbeUtil.unwrap(idxMap[heroId], "missing heroIdx")
        let modelIdx = try E2EProbeUtil.unwrap(idxMap[modelId], "missing modelIdx")
        let slabB8 = lib.itemsCardExtendedMetaSlab(itemIndices: [heroIdx], fieldsMask: CardMetaSlabMask.aiEnrichment)
        try E2EProbeUtil.expect(
            (slabB8[0]?.aiEnrichment?.caption?.count ?? 0) == 120,
            "expected #78 bit 8 caption truncated to 120 chars, got \(slabB8[0]?.aiEnrichment?.caption?.count ?? -1)"
        )

        // 5b. AIGC Lineage Reconcile (dryRun -> apply -> live #78 bit 9 `lnk`)
        let dryLin = try E2EProbeUtil.unwrap(lib.reconcileAIGCLinks(dryRun: true), "aigc_links.reconcile dryRun failed")
        let slabBeforeLin = lib.itemsCardExtendedMetaSlab(itemIndices: [heroIdx], fieldsMask: CardMetaSlabMask.revLinks)
        let applyLin = try E2EProbeUtil.unwrap(lib.reconcileAIGCLinks(dryRun: false), "aigc_links.reconcile apply failed")
        let slabAfterLin = lib.itemsCardExtendedMetaSlab(itemIndices: [heroIdx, modelIdx], fieldsMask: CardMetaSlabMask.revLinks)
        try E2EProbeUtil.expect(
            dryLin.created >= 1
                && slabBeforeLin[0]?.linkCount == nil
                && applyLin.created >= 1
                && (slabAfterLin[0]?.linkCount ?? 0) >= 1
                && (slabAfterLin[1]?.linkCount ?? 0) >= 1,
            "AIGC lineage reconcile mismatch: dry=\(dryLin) apply=\(applyLin) slab=\(slabAfterLin)"
        )

        // 5c. Condition Properties + DSL v3 + Bilingual Relative Dates
        let catalog = VLMCopilotEngine.syncDynamicConditionsSchema(from: lib)
        let requiredFields: Set<String> = ["aestheticScore", "c2paSource", "vlmStyle", "eyesClosed", "isUtility"]
        let missingFields = requiredFields.subtracting(catalog.map(\.name))
        try E2EProbeUtil.expect(missingFields.isEmpty, "Missing DSL fields: \(missingFields.sorted())")
        let dslAesthetic = v095QueryIds(lib, q: "aesthetic>=0.85")
        let dslStyle = v095QueryIds(lib, q: "style:cyberpunk lighting:volumetric mood:dramatic")
        let dslC2paCam = v095QueryIds(lib, q: "c2pa:camera")
        let dslC2paAi = v095QueryIds(lib, q: "c2pa:ai_generated")
        let dslTodayZh = v095QueryIds(lib, q: "btime:今天")
        let dslTodayEn = v095QueryIds(lib, q: "btime:today")
        let dslYdayZh = v095QueryIds(lib, q: "btime:昨天")
        let dslLast7Zh = v095QueryIds(lib, q: "btime:最近7天")
        let condJSON = #"[{"match":"AND","rules":[{"property":"aestheticScore","method":">=","value":[0.9]},{"property":"c2paSource","method":"equal","value":"camera"},{"property":"vlmStyle","method":"contain","value":"cyber"}]}]"#
        let condHits = v095QueryIds(lib, conditionsJSON: condJSON)
        let condEyesClosed = v095QueryIds(lib, conditionsJSON: #"[{"match":"AND","rules":[{"property":"eyesClosed","method":"equal","value":"true"},{"property":"isUtility","method":"equal","value":"true"}]}]"#)

        try E2EProbeUtil.expect(
            dslAesthetic == Set([heroId])
                && dslStyle == Set([heroId])
                && dslC2paCam == Set([heroId])
                && dslC2paAi == Set([blurId])
                && dslTodayZh == Set([heroId])
                && dslTodayEn == Set([heroId])
                && dslYdayZh == Set([blurId])
                && dslLast7Zh == Set([heroId, blurId])
                && condHits == Set([heroId])
                && condEyesClosed == Set([blurId]),
            "DSL v3 / conditions / relative dates mismatch: catalog=\(catalog.count) aes=\(dslAesthetic) style=\(dslStyle) cam=\(dslC2paCam) ai=\(dslC2paAi) today=\(dslTodayZh)/\(dslTodayEn) yday=\(dslYdayZh) last7=\(dslLast7Zh) cond=\(condHits) eyes=\(condEyesClosed)"
        )

        // 5d. Pure-Rust mmap VecIndex: OP_DELETE (`removeBatch` + `compact`) + 3 new zero-slot modes
        let dim: UInt32 = 16
        let vec = try E2EProbeUtil.unwrap(TroveVecIndexHandle(indexDir: vecDir.path, dim: dim), "TroveVecIndexHandle open failed")
        let vA1 = v095NormalizedVector(seed: [1.0, 0.05, 0.0, 0.0], dim: Int(dim))
        let vA2 = v095NormalizedVector(seed: [0.98, 0.12, 0.0, 0.0], dim: Int(dim))
        let vA3 = v095NormalizedVector(seed: [0.96, -0.10, 0.0, 0.0], dim: Int(dim))
        let vB1 = v095NormalizedVector(seed: [0.0, 0.0, 1.0, 0.04], dim: Int(dim))
        let vB2 = v095NormalizedVector(seed: [0.0, 0.0, 0.99, -0.06], dim: Int(dim))
        let vOut = v095NormalizedVector(seed: [0.0, 0.0, 0.0, 0.0, 0.0, 1.0], dim: Int(dim))

        let upsertedVecs = vec.upsertBatch(
            itemUids: [101, 102, 103, 201, 202, 301],
            vectorsFlat: vA1 + vA2 + vA3 + vB1 + vB2 + vOut
        )
        try E2EProbeUtil.expect(upsertedVecs == 6, "VecIndex upsertBatch expected 6, got \(upsertedVecs)")

        // Mode 1: `get_vectors_batch`
        let batchVecs = vec.getVectorsBatch(uids: [101, 201, 9999])
        try E2EProbeUtil.expect(
            batchVecs.count == 2 && batchVecs[101]?.count == Int(dim) && batchVecs[201]?.count == Int(dim) && batchVecs[9999] == nil,
            "get_vectors_batch mismatch: keys=\(Array(batchVecs.keys))"
        )

        // Mode 2: `recipe_search` (positive A1 - negative B1, excluding seed terms)
        let recipeRes = vec.recipeSearch(
            terms: [TroveVecRecipeTerm(itemUid: 101, weight: 1.0), TroveVecRecipeTerm(itemUid: 201, weight: -0.6)],
            excludeTermUids: true,
            topK: 10
        )
        let topRecipeUids = recipeRes.hits.prefix(2).map(\.itemUid)
        try E2EProbeUtil.expect(
            Set(topRecipeUids) == Set([102, 103])
                && !recipeRes.hits.contains(where: { $0.itemUid == 101 || $0.itemUid == 201 }),
            "recipe_search mismatch: hits=\(recipeRes.hits.map(\.itemUid))"
        )

        // Mode 3: `cluster_uids`
        let clusterRes = vec.clusterUids([101, 102, 103, 201, 202, 301], threshold: 0.85, maxClusters: 6)
        let clusterSets = Set(clusterRes.clusters.map { Set($0.uids) })
        try E2EProbeUtil.expect(
            clusterSets == Set([Set([101, 102, 103]), Set([201, 202])])
                && clusterRes.unclusteredUids == [301],
            "cluster_uids mismatch: clusters=\(clusterRes.clusters.map(\.uids)) unclustered=\(clusterRes.unclusteredUids)"
        )

        // OP_DELETE (`removeBatch`) + `compact` + persistence across reopen
        let removed = vec.removeBatch(itemUids: [102])
        let stAfterDel = try E2EProbeUtil.unwrap(vec.stats(), "vec stats after removeBatch failed")
        let batchAfterDel = vec.getVectorsBatch(uids: [101, 102, 103])
        let compacted = vec.compact()
        let stAfterCompact = try E2EProbeUtil.unwrap(vec.stats(), "vec stats after compact failed")
        vec.close()

        let vecReopen = try E2EProbeUtil.unwrap(TroveVecIndexHandle(indexDir: vecDir.path, dim: dim), "VecIndex reopen failed")
        defer { vecReopen.close() }
        let stReopen = try E2EProbeUtil.unwrap(vecReopen.stats(), "vec stats after reopen failed")
        try E2EProbeUtil.expect(
            removed >= 0
                && stAfterDel.aliveCount == 5 && stAfterDel.tombstones == 1
                && batchAfterDel[102] == nil && batchAfterDel.count == 2
                && compacted >= 0
                && stAfterCompact.aliveCount == 5 && stAfterCompact.tombstones == 0
                && stReopen.aliveCount == 5 && vecReopen.getVector(itemUid: 102) == nil && vecReopen.getVector(itemUid: 101) != nil,
            "VecIndex OP_DELETE/compact/reopen mismatch: del=\(stAfterDel) compact=\(stAfterCompact) reopen=\(stReopen)"
        )

        return ProbeCaseOutcome(
            detail: "Batch AI/Quality/Text, conditions + DSL v3 + bilingual dates, AIGC lineage (#78 bit 9), and VecIndex OP_DELETE + 3 modes PASS",
            metrics: [
                "condition_props": catalog.count,
                "aigc_links_created": applyLin.created,
                "vec_clusters": clusterRes.clusters.count,
                "vec_alive_after_compact": stReopen.aliveCount,
            ]
        )
    }
}

// MARK: - 6. MCP 2.5 (`--toolset`, `roots`, `list_libraries`/`switch_library`, `item_contact_sheet`, `NO_MCP`)

@MainActor
private func runV095Mcp25ToolsetRootsMultiLibContactSheetAndNoMcp(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "v095", name: "v095_mcp25_toolset_roots_multilib_contact_sheet_and_no_mcp") {
        let caseDir = try E2EProbeUtil.makeTempDir("v095_mcp25", under: tempRoot)
        let stateDir = try E2EProbeUtil.makeTempDir("state", under: caseDir)
        let libAURL = try E2EProbeUtil.makeTempManagedLib(under: caseDir, name: "McpLibA")
        let libBURL = try E2EProbeUtil.makeTempManagedLib(under: caseDir, name: "McpLibB")
        let allowedRoot = try E2EProbeUtil.makeTempDir("AllowedExportRoot", under: caseDir)
        let forbiddenDir = try E2EProbeUtil.makeTempDir("ForbiddenExportRoot", under: caseDir)

        let imgA1 = caseDir.appendingPathComponent("a_pub1.png")
        let imgA2 = caseDir.appendingPathComponent("a_pub2.png")
        let imgASec = caseDir.appendingPathComponent("a_secret.png")
        let imgB1 = caseDir.appendingPathComponent("b_pub1.png")
        try E2EProbeUtil.expect(
            E2EProbeUtil.writeSyntheticImage(to: imgA1, width: 96, height: 96, r: 50, g: 160, b: 220, type: .png)
                && E2EProbeUtil.writeSyntheticImage(to: imgA2, width: 96, height: 96, r: 220, g: 140, b: 40, type: .png)
                && E2EProbeUtil.writeSyntheticImage(to: imgASec, width: 96, height: 96, r: 200, g: 30, b: 50, type: .png)
                && E2EProbeUtil.writeSyntheticImage(to: imgB1, width: 96, height: 96, r: 60, g: 200, b: 100, type: .png),
            "failed to create synthetic images for MCP 2.5"
        )

        // Seed LibA with 2 public items + 1 Private Vault (NO_MCP) item
        var pubA1 = ""
        var pubA2 = ""
        var secretA = ""
        do {
            let (stA, libA) = try await E2EProbeUtil.openManagedAppState(at: libAURL)
            defer {
                stA.ingestManager.shutdown()
                stA.libraryWatcher?.stop()
            }
            let vaultFid = try E2EProbeUtil.unwrap(E2EProbeUtil.createFolder(name: "SecretVault", in: stA), "create vault folder failed")
            let pubIds = E2EProbeUtil.importFiles([imgA1.path, imgA2.path], into: stA, tags: ["public"])
            let secIds = E2EProbeUtil.importFiles([imgASec.path], into: stA, folderId: vaultFid, tags: ["top_secret"])
            try E2EProbeUtil.expect(pubIds.count == 2 && secIds.count == 1, "LibA import mismatch")
            pubA1 = pubIds[0]
            pubA2 = pubIds[1]
            secretA = secIds[0]
            let vfRes = libA.workflowMutate(op: "vault_folders.set", payload: ["folderIds": [vaultFid]])
            try E2EProbeUtil.expect(FFIJSON.isSuccess(vfRes), "vault_folders.set on LibA failed")
            libA.checkpoint(truncate: true)
        }

        // Seed LibB with 1 public item
        do {
            let (stB, libB) = try await E2EProbeUtil.openManagedAppState(at: libBURL)
            defer {
                stB.ingestManager.shutdown()
                stB.libraryWatcher?.stop()
            }
            let bIds = E2EProbeUtil.importFiles([imgB1.path], into: stB, tags: ["lib_b"])
            try E2EProbeUtil.expect(bIds.count == 1, "LibB import mismatch")
            libB.checkpoint(truncate: true)
        }

        let selfBin = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.path
        let initReq: [String: Any] = [
            "jsonrpc": "2.0",
            "id": 1,
            "method": "initialize",
            "params": ["protocolVersion": "2025-03-26", "capabilities": [:], "clientInfo": ["name": "TroveVerify", "version": "0.9.5"]],
        ]
        let listToolsReq: [String: Any] = ["jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": [:]]

        // 6a. Verify `--toolset core|curate|full` RO & RW exact tool surface counts
        let rCoreRO = E2EProbeUtil.runMCPProcess(
            executablePath: selfBin,
            arguments: ["--mcp", "--lib", libAURL.path, "--state-dir", stateDir.path, "--toolset", "core"],
            requests: [initReq, listToolsReq]
        )
        let rCoreRW = E2EProbeUtil.runMCPProcess(
            executablePath: selfBin,
            arguments: ["--mcp", "--lib", libAURL.path, "--state-dir", stateDir.path, "--toolset", "core", "--allow-write"],
            requests: [initReq, listToolsReq]
        )
        let rCurateRO = E2EProbeUtil.runMCPProcess(
            executablePath: selfBin,
            arguments: ["--mcp", "--lib", libAURL.path, "--state-dir", stateDir.path, "--toolset", "curate"],
            requests: [initReq, listToolsReq]
        )
        let rFullRO = E2EProbeUtil.runMCPProcess(
            executablePath: selfBin,
            arguments: ["--mcp", "--lib", libAURL.path, "--state-dir", stateDir.path, "--toolset", "full"],
            requests: [initReq, listToolsReq]
        )

        let nCoreRO = v095ExtractMcpToolNames(rCoreRO.responses[2]).count
        let nCoreRW = v095ExtractMcpToolNames(rCoreRW.responses[2]).count
        let nCurateRO = v095ExtractMcpToolNames(rCurateRO.responses[2]).count
        let nFullRO = v095ExtractMcpToolNames(rFullRO.responses[2]).count
        try E2EProbeUtil.expect(
            nCoreRO == 13 && nCoreRW == 18 && nCurateRO == 32 && nFullRO == 33,
            "MCP 3.0 toolset counts mismatch: coreRO=\(nCoreRO)(13) coreRW=\(nCoreRW)(18) curateRO=\(nCurateRO)(32) fullRO=\(nFullRO)(33)"
        )

        // 6b. Full RW session with `--allow-root`: tools/list (84), list_libraries, switch_library,
        //     item_contact_sheet, NO_MCP zero-oracle isolation, and roots-gated export_to_root
        let fullSession = E2EProbeUtil.runMCPProcess(
            executablePath: selfBin,
            arguments: [
                "--mcp", "--lib", libAURL.path, "--state-dir", stateDir.path,
                "--allow-write", "--toolset", "full", "--allow-root", allowedRoot.path,
            ],
            requests: [
                initReq,
                listToolsReq,
                ["jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": ["name": "list_libraries", "arguments": [:]]],
                ["jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": ["name": "item_contact_sheet", "arguments": ["ids": [pubA1, pubA2], "cell_size": 128, "format": "jpeg"]]],
                ["jsonrpc": "2.0", "id": 5, "method": "tools/call", "params": ["name": "item_contact_sheet", "arguments": ["ids": [pubA1, secretA]]]],
                ["jsonrpc": "2.0", "id": 6, "method": "tools/call", "params": ["name": "item_get", "arguments": ["id": secretA]]],
                ["jsonrpc": "2.0", "id": 7, "method": "tools/call", "params": ["name": "export_to_root", "arguments": ["ids": [pubA1], "out_dir": forbiddenDir.path, "dry_run": false]]],
                ["jsonrpc": "2.0", "id": 8, "method": "tools/call", "params": ["name": "export_to_root", "arguments": ["ids": [secretA], "out_dir": allowedRoot.path, "dry_run": false]]],
                ["jsonrpc": "2.0", "id": 9, "method": "tools/call", "params": ["name": "export_to_root", "arguments": ["ids": [pubA1], "out_dir": allowedRoot.path, "dry_run": false]]],
                ["jsonrpc": "2.0", "id": 10, "method": "tools/call", "params": ["name": "switch_library", "arguments": ["path": libBURL.path]]],
                ["jsonrpc": "2.0", "id": 11, "method": "tools/call", "params": ["name": "library_info", "arguments": [:]]],
            ]
        )

        let nFullRW = v095ExtractMcpToolNames(fullSession.responses[2]).count
        let listLibsRes = E2EProbeUtil.parseMCPToolResult(fullSession.responses[3])
        let sheetOkRes = E2EProbeUtil.parseMCPToolResult(fullSession.responses[4])
        let sheetImages = v095ExtractMcpImageBlocks(fullSession.responses[4])
        let sheetSecretRes = E2EProbeUtil.parseMCPToolResult(fullSession.responses[5])
        let secretGetRes = E2EProbeUtil.parseMCPToolResult(fullSession.responses[6])
        let exportForbiddenRes = E2EProbeUtil.parseMCPToolResult(fullSession.responses[7])
        let exportSecretRes = E2EProbeUtil.parseMCPToolResult(fullSession.responses[8])
        let exportAllowedRes = E2EProbeUtil.parseMCPToolResult(fullSession.responses[9])
        let switchRes = E2EProbeUtil.parseMCPToolResult(fullSession.responses[10])
        let infoBRes = E2EProbeUtil.parseMCPToolResult(fullSession.responses[11])

        let allowedExportFiles = (try? FileManager.default.contentsOfDirectory(atPath: allowedRoot.path)) ?? []
        let forbiddenExportFiles = (try? FileManager.default.contentsOfDirectory(atPath: forbiddenDir.path)) ?? []
        let libBName = (infoBRes.obj?["name"] as? String) ?? ""

        let passed = fullSession.exitCode == 0
            && nFullRW == 84
            && !listLibsRes.isError && listLibsRes.obj != nil
            && !sheetOkRes.isError && sheetImages.count == 1
            && sheetSecretRes.isError && !sheetSecretRes.text.contains("top_secret")
            && secretGetRes.isError
            && exportForbiddenRes.isError && forbiddenExportFiles.isEmpty
            && exportSecretRes.isError
            && !exportAllowedRes.isError && !allowedExportFiles.isEmpty
            && !switchRes.isError
            && !infoBRes.isError && libBName == "McpLibB"

        return ProbeCaseOutcome(
            passed: passed,
            detail: passed
                ? "MCP 3.0 PASS: toolset(core=13/18, curate=32, full=33/84), list/switch_library->McpLibB, item_contact_sheet(1 image block), roots whitelist & NO_MCP zero-leak"
                : "exit=\(fullSession.exitCode) fullRW=\(nFullRW) listLibsErr=\(listLibsRes.isError) sheetOkErr=\(sheetOkRes.isError)(imgs=\(sheetImages.count)) sheetSecErr=\(sheetSecretRes.isError) getSecErr=\(secretGetRes.isError) expForbErr=\(exportForbiddenRes.isError) expSecErr=\(exportSecretRes.isError) expOkErr=\(exportAllowedRes.isError)(files=\(allowedExportFiles.count)) switchErr=\(switchRes.isError) libB=\(libBName)",
            metrics: [
                "tools_core_ro": nCoreRO,
                "tools_core_rw": nCoreRW,
                "tools_curate_ro": nCurateRO,
                "tools_full_ro": nFullRO,
                "tools_full_rw": nFullRW,
                "exported_files": allowedExportFiles.count,
            ]
        )
    }
}

// MARK: - 7. Appcast v2 Canonical Payload & Cryptographic Signature Verification

@MainActor
private func runV095AppcastV2CanonicalSignatureVerification(tempRoot: URL) async -> E2ECaseResult {
    _ = tempRoot
    return await E2EProbeUtil.runCase(suite: "v095", name: "v095_appcast_v2_canonical_signature_verification") {
        // Generate ephemeral ECDSA P-256 keypair purely with Security.framework (0 external binaries)
        let keyAttrs: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits: 256,
        ]
        var keyErr: Unmanaged<CFError>?
        let privateKey = try E2EProbeUtil.unwrap(
            SecKeyCreateRandomKey(keyAttrs as CFDictionary, &keyErr),
            "SecKeyCreateRandomKey failed: \(keyErr?.takeRetainedValue().localizedDescription ?? "nil")"
        )
        let publicKey = try E2EProbeUtil.unwrap(SecKeyCopyPublicKey(privateKey), "SecKeyCopyPublicKey failed")
        var pubErr: Unmanaged<CFError>?
        let rawPubData = try E2EProbeUtil.unwrap(
            SecKeyCopyExternalRepresentation(publicKey, &pubErr) as Data?,
            "SecKeyCopyExternalRepresentation failed: \(pubErr?.takeRetainedValue().localizedDescription ?? "nil")"
        )
        try E2EProbeUtil.expect(rawPubData.count == 65 && rawPubData[0] == 0x04, "expected 65-byte uncompressed P-256 key, got \(rawPubData.count)")

        // Wrap raw uncompressed P-256 key in standard X.509 SubjectPublicKeyInfo (SPKI) DER -> PEM
        let spkiHeader: [UInt8] = [
            0x30, 0x59,
            0x30, 0x13,
            0x06, 0x07, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01,
            0x06, 0x08, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07,
            0x03, 0x42, 0x00,
        ]
        var spkiDER = Data(spkiHeader)
        spkiDER.append(rawPubData)
        let pemBody = spkiDER.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
        let publicKeyPEM = "-----BEGIN PUBLIC KEY-----\n\(pemBody)\n-----END PUBLIC KEY-----\n"

        let version = "0.9.5"
        let downloadURL = "https://releases.trove.example/Trove-0.9.5-arm64.dmg"
        let sha256Upper = "ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789"
        let minOS = "15.0"

        // 1. Canonical v2 payload format check (exact LF layout, lowercase sha256, NO trailing newline)
        let canonical = TroveUpdateChecker.canonicalAppcastV2Payload(
            version: version,
            downloadURL: downloadURL,
            sha256: sha256Upper,
            minimumSystemVersion: minOS
        )
        let expectedCanonical = "trove-appcast-v2\n\(version)\n\(downloadURL)\n\(sha256Upper.lowercased())\n\(minOS)"
        try E2EProbeUtil.expect(
            String(data: canonical, encoding: .utf8) == expectedCanonical,
            "canonicalAppcastV2Payload mismatch"
        )

        var signErr: Unmanaged<CFError>?
        let sigData = try E2EProbeUtil.unwrap(
            SecKeyCreateSignature(privateKey, .ecdsaSignatureMessageX962SHA256, canonical as CFData, &signErr) as Data?,
            "SecKeyCreateSignature failed: \(signErr?.takeRetainedValue().localizedDescription ?? "nil")"
        )
        let sigB64 = sigData.base64EncodedString()

        // 2. Valid v2 signature passes (even with uppercase sha256 normalized inside verifier)
        let validErr = TroveUpdateChecker.verifyAppcastSignature(
            schemaVersion: 2,
            version: version,
            downloadURL: downloadURL,
            sha256: sha256Upper,
            minimumSystemVersion: minOS,
            signatureBase64: sigB64,
            signatureAlgorithm: "v2-ecdsa-sha256",
            publicKeyPEM: publicKeyPEM
        )

        // 3. Tampering downloadURL / version / sha256 / minOS MUST fail closed (-14)
        let tamperUrlErr = TroveUpdateChecker.verifyAppcastSignature(
            schemaVersion: 2, version: version,
            downloadURL: "https://evil.trove.example/Trove-0.9.5-arm64.dmg",
            sha256: sha256Upper, minimumSystemVersion: minOS,
            signatureBase64: sigB64, signatureAlgorithm: "v2-ecdsa-sha256", publicKeyPEM: publicKeyPEM
        )
        let tamperVerErr = TroveUpdateChecker.verifyAppcastSignature(
            schemaVersion: 2, version: "0.9.6",
            downloadURL: downloadURL, sha256: sha256Upper, minimumSystemVersion: minOS,
            signatureBase64: sigB64, signatureAlgorithm: "v2-ecdsa-sha256", publicKeyPEM: publicKeyPEM
        )

        // 4. v1 downgrade (`schemaVersion: 1` or legacy `sha256-pem-base64`) MUST fail closed (-15)
        let v1SchemaErr = TroveUpdateChecker.verifyAppcastSignature(
            schemaVersion: 1, version: version,
            downloadURL: downloadURL, sha256: sha256Upper, minimumSystemVersion: minOS,
            signatureBase64: sigB64, signatureAlgorithm: "v2-ecdsa-sha256", publicKeyPEM: publicKeyPEM
        )
        let v1AlgErr = TroveUpdateChecker.verifyAppcastSignature(
            schemaVersion: 2, version: version,
            downloadURL: downloadURL, sha256: sha256Upper, minimumSystemVersion: minOS,
            signatureBase64: sigB64, signatureAlgorithm: "sha256-pem-base64", publicKeyPEM: publicKeyPEM
        )

        // 5. Missing signature with pinned public key MUST fail closed (-8)
        let missingSigErr = TroveUpdateChecker.verifyAppcastSignature(
            schemaVersion: 2, version: version,
            downloadURL: downloadURL, sha256: sha256Upper, minimumSystemVersion: minOS,
            signatureBase64: nil, signatureAlgorithm: nil, publicKeyPEM: publicKeyPEM
        )

        // 6. Newline injection in version field MUST fail closed (-16)
        let injectionErr = TroveUpdateChecker.verifyAppcastSignature(
            schemaVersion: 2, version: "0.9.5\ninjected",
            downloadURL: downloadURL, sha256: sha256Upper, minimumSystemVersion: minOS,
            signatureBase64: sigB64, signatureAlgorithm: "v2-ecdsa-sha256", publicKeyPEM: publicKeyPEM
        )

        // 7. Intel x86_64 + macOS 13.0 canonical v2 payload & ECDSA P-256 verification
        let x86DownloadURL = "https://releases.trove.example/Trove-0.9.5-x86_64.dmg"
        let x86MinOS = "13.0"
        let canonicalX86 = TroveUpdateChecker.canonicalAppcastV2Payload(
            version: version,
            downloadURL: x86DownloadURL,
            sha256: sha256Upper,
            minimumSystemVersion: x86MinOS
        )
        let expectedCanonicalX86 = "trove-appcast-v2\n\(version)\n\(x86DownloadURL)\n\(sha256Upper.lowercased())\n\(x86MinOS)"
        let x86CanonicalOk = String(data: canonicalX86, encoding: .utf8) == expectedCanonicalX86
        var signX86Err: Unmanaged<CFError>?
        let sigX86Data = try E2EProbeUtil.unwrap(
            SecKeyCreateSignature(privateKey, .ecdsaSignatureMessageX962SHA256, canonicalX86 as CFData, &signX86Err) as Data?,
            "SecKeyCreateSignature(x86_64) failed: \(signX86Err?.takeRetainedValue().localizedDescription ?? "nil")"
        )
        let sigX86B64 = sigX86Data.base64EncodedString()
        let validX86Err = TroveUpdateChecker.verifyAppcastSignature(
            schemaVersion: 2, version: version,
            downloadURL: x86DownloadURL, sha256: sha256Upper, minimumSystemVersion: x86MinOS,
            signatureBase64: sigX86B64, signatureAlgorithm: "v2-ecdsa-sha256", publicKeyPEM: publicKeyPEM
        )
        let tamperX86MinOSErr = TroveUpdateChecker.verifyAppcastSignature(
            schemaVersion: 2, version: version,
            downloadURL: x86DownloadURL, sha256: sha256Upper, minimumSystemVersion: "15.0",
            signatureBase64: sigX86B64, signatureAlgorithm: "v2-ecdsa-sha256", publicKeyPEM: publicKeyPEM
        )
        let x86AppcastOk = x86CanonicalOk && validX86Err == nil && tamperX86MinOSErr?.code == -14

        // 8. Live arch compatibility (`x86_64`, `arm64`, `universal`) via TroveUpdateChecker + loopback HTTP appcast v2
        let mockServer = VerifyLoopbackHTTPServer()
        try E2EProbeUtil.expect(mockServer.start() && mockServer.port > 0, "failed starting loopback appcast mock server")
        defer { mockServer.stop() }

        let prevAppcastEnv = getenv("TROVE_APPCAST_URL").map { String(cString: $0) }
        let prevPubKeyEnv = getenv("TROVE_UPDATE_PUBKEY").map { String(cString: $0) }
        let lastCheckedKey = "trove.v08.lastUpdateCheckAt"
        let prevLastCheckedObj = UserDefaults.standard.object(forKey: lastCheckedKey)
        defer {
            if let prevAppcastEnv { setenv("TROVE_APPCAST_URL", prevAppcastEnv, 1) }
            else { unsetenv("TROVE_APPCAST_URL") }
            if let prevPubKeyEnv { setenv("TROVE_UPDATE_PUBKEY", prevPubKeyEnv, 1) }
            else { unsetenv("TROVE_UPDATE_PUBKEY") }
            if let prevLastCheckedObj { UserDefaults.standard.set(prevLastCheckedObj, forKey: lastCheckedKey) }
            else { UserDefaults.standard.removeObject(forKey: lastCheckedKey) }
        }
        setenv("TROVE_UPDATE_PUBKEY", publicKeyPEM, 1)

        for arch in ["x86_64", "arm64", "universal"] {
            let archVer = "99.0.0"
            let archURL = "https://releases.trove.example/Trove-\(archVer)-\(arch).dmg"
            let archCanonical = TroveUpdateChecker.canonicalAppcastV2Payload(
                version: archVer,
                downloadURL: archURL,
                sha256: sha256Upper,
                minimumSystemVersion: x86MinOS
            )
            var archSignErr: Unmanaged<CFError>?
            let archSig = try E2EProbeUtil.unwrap(
                SecKeyCreateSignature(privateKey, .ecdsaSignatureMessageX962SHA256, archCanonical as CFData, &archSignErr) as Data?,
                "SecKeyCreateSignature(\(arch)) failed: \(archSignErr?.takeRetainedValue().localizedDescription ?? "nil")"
            )
            let doc: [String: Any] = [
                "schemaVersion": 2,
                "latest": [
                    "version": archVer,
                    "url": archURL,
                    "sha256": sha256Upper.lowercased(),
                    "minimumSystemVersion": x86MinOS,
                    "arch": arch,
                    "signature": archSig.base64EncodedString(),
                    "signatureAlgorithm": "v2-ecdsa-sha256",
                ],
            ]
            let body = try JSONSerialization.data(withJSONObject: doc)
            mockServer.register(path: "/appcast-\(arch).json", contentType: "application/json", body: body)
        }

        let checker = TroveUpdateChecker.shared
        @MainActor func probeArchFeed(_ arch: String) async -> (accepted: Bool, failedMsg: String?) {
            setenv("TROVE_APPCAST_URL", "http://127.0.0.1:\(mockServer.port)/appcast-\(arch).json", 1)
            await checker.checkForUpdates(presentAlertIfInteractive: false, isSilentBackground: false)
            switch checker.state {
            case .updateAvailable(let rel):
                return (rel.arch == arch && rel.minimumSystemVersion == x86MinOS, nil)
            case .failed(let msg):
                return (false, msg)
            default:
                return (false, nil)
            }
        }

        let resX86 = await probeArchFeed("x86_64")
        let resArm = await probeArchFeed("arm64")
        let resUni = await probeArchFeed("universal")
        #if arch(x86_64)
        let archCompatOk = resX86.accepted
            && !resArm.accepted && (resArm.failedMsg?.contains("arm64") == true)
            && resUni.accepted
        #elseif arch(arm64)
        let archCompatOk = !resX86.accepted && (resX86.failedMsg?.contains("x86_64") == true)
            && resArm.accepted
            && resUni.accepted
        #else
        let archCompatOk = resX86.accepted && resArm.accepted && resUni.accepted
        #endif

        // 9. Cross-arch IEEE-754 TroveFloat16 software edge cases (0, -0, 1.0, -2.5, subnormal, Inf, NaN)
        //    & BC7 L0 mip-chain byte parity (`expectedTotalBC7Bytes(64, 4) == 5440`).
        let negZero: Float = -0.0
        let minSubnormal = Float(bitPattern: 0x3380_0000) // 2^-24 (smallest binary16 subnormal 0x0001)
        let maxSubnormal = TroveFloat16.softwareHalfBitsToFloat(0x03FF)
        let nanBits = TroveFloat16.softwareFloatToHalfBits(.nan)
        let float16Ok = TroveFloat16.softwareFloatToHalfBits(0.0) == 0x0000
            && TroveFloat16.softwareHalfBitsToFloat(0x0000).bitPattern == 0x0000_0000
            && TroveFloat16.softwareFloatToHalfBits(negZero) == 0x8000
            && TroveFloat16.softwareHalfBitsToFloat(0x8000).bitPattern == 0x8000_0000
            && TroveFloat16.softwareFloatToHalfBits(1.0) == 0x3C00
            && TroveFloat16.softwareHalfBitsToFloat(0x3C00) == 1.0
            && TroveFloat16.softwareFloatToHalfBits(-2.5) == 0xC100
            && TroveFloat16.softwareHalfBitsToFloat(0xC100) == -2.5
            && TroveFloat16.softwareFloatToHalfBits(minSubnormal) == 0x0001
            && TroveFloat16.softwareHalfBitsToFloat(0x0001) == minSubnormal
            && TroveFloat16.softwareFloatToHalfBits(-minSubnormal) == 0x8001
            && TroveFloat16.softwareHalfBitsToFloat(0x8001) == -minSubnormal
            && maxSubnormal > 0
            && TroveFloat16.softwareFloatToHalfBits(maxSubnormal) == 0x03FF
            && TroveFloat16.softwareFloatToHalfBits(.infinity) == 0x7C00
            && TroveFloat16.softwareFloatToHalfBits(-.infinity) == 0xFC00
            && TroveFloat16.softwareHalfBitsToFloat(0x7C00) == .infinity
            && TroveFloat16.softwareHalfBitsToFloat(0xFC00) == -.infinity
            && TroveFloat16.softwareFloatToHalfBits(100_000.0) == 0x7C00
            && (nanBits & 0x7C00) == 0x7C00 && (nanBits & 0x03FF) != 0
            && TroveFloat16.softwareHalfBitsToFloat(nanBits).isNaN
            && TroveFloat16.softwareHalfBitsToFloat(0x7E00).isNaN
            && TroveFloat16.toBits(1.0) == 0x3C00
            && TroveFloat16.fromBits(0xC100) == -2.5

        let bc7Bytes = AtlasTileRasterizer.expectedTotalBC7Bytes(cellPx: 64, mipCount: 4)
        let bc7ParityOk = (bc7Bytes == 5440)
            && (bc7Bytes == AtlasTileRasterizer.expectedTotalAstcBytes(cellPx: 128, mipCount: 4, blockSize: 8))

        let passed = validErr == nil
            && tamperUrlErr?.code == -14
            && tamperVerErr?.code == -14
            && v1SchemaErr?.code == -15
            && v1AlgErr?.code == -15
            && missingSigErr?.code == -8
            && injectionErr?.code == -16
            && x86AppcastOk
            && archCompatOk
            && float16Ok
            && bc7ParityOk

        return ProbeCaseOutcome(
            passed: passed,
            detail: passed
                ? "Appcast v2 canonical ECDSA P-256 (arm64/15.0 + x86_64/13.0) + arch compat (x86_64/arm64/universal) + TroveFloat16 edge cases + BC7 64x4=5440B parity PASS"
                : "valid=\(String(describing: validErr)) url=\(String(describing: tamperUrlErr?.code)) ver=\(String(describing: tamperVerErr?.code)) v1s=\(String(describing: v1SchemaErr?.code)) v1a=\(String(describing: v1AlgErr?.code)) miss=\(String(describing: missingSigErr?.code)) inj=\(String(describing: injectionErr?.code)) x86=\(x86AppcastOk) archCompat=\(archCompatOk)(x86=\(resX86.accepted),arm=\(resArm.accepted),uni=\(resUni.accepted)) f16=\(float16Ok) bc7=\(bc7ParityOk)(\(bc7Bytes))"
        )
    }
}

// MARK: - 8. CoreSpotlight Private Vault Zero-Leak Filter & Searchable Item Contract

@MainActor
private func runV095CoreSpotlightPrivateVaultZeroLeak(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "v095", name: "v095_corespotlight_private_vault_zero_leak") {
        let caseDir = try E2EProbeUtil.makeTempDir("v095_corespotlight_vault", under: tempRoot)
        let libURL = try E2EProbeUtil.makeTempManagedLib(under: caseDir, name: "SpotlightVault")

        let imgPub = caseDir.appendingPathComponent("public_poster.png")
        let imgVaultRoot = caseDir.appendingPathComponent("vault_root_doc.png")
        let imgVaultChild = caseDir.appendingPathComponent("vault_child_doc.png")
        try E2EProbeUtil.expect(
            E2EProbeUtil.writeSyntheticImage(to: imgPub, width: 64, height: 64, r: 40, g: 150, b: 220, type: .png)
                && E2EProbeUtil.writeSyntheticImage(to: imgVaultRoot, width: 64, height: 64, r: 180, g: 40, b: 40, type: .png)
                && E2EProbeUtil.writeSyntheticImage(to: imgVaultChild, width: 64, height: 64, r: 120, g: 30, b: 90, type: .png),
            "failed to create synthetic images"
        )

        let (appState, lib) = try await E2EProbeUtil.openManagedAppState(at: libURL)
        defer {
            appState.ingestManager.shutdown()
            appState.libraryWatcher?.stop()
        }

        let pubFolder = try E2EProbeUtil.unwrap(E2EProbeUtil.createFolder(name: "PublicDesign", in: appState), "create pubFolder failed")
        let vaultRoot = try E2EProbeUtil.unwrap(E2EProbeUtil.createFolder(name: "PrivateVaultRoot", in: appState), "create vaultRoot failed")
        let vaultChild = try E2EProbeUtil.unwrap(E2EProbeUtil.createFolder(name: "VaultSubfolder", parentId: vaultRoot, in: appState), "create vaultChild failed")

        let pubIds = E2EProbeUtil.importFiles([imgPub.path], into: appState, folderId: pubFolder, tags: ["brand"])
        let vrIds = E2EProbeUtil.importFiles([imgVaultRoot.path], into: appState, folderId: vaultRoot, tags: ["confidential"])
        let vcIds = E2EProbeUtil.importFiles([imgVaultChild.path], into: appState, folderId: vaultChild, tags: ["confidential_sub"])
        try E2EProbeUtil.expect(pubIds.count == 1 && vrIds.count == 1 && vcIds.count == 1, "import mismatch")

        let libKey = appState.currentVaultLibraryKey ?? TrovePaths.libraryKey(for: libURL)
        let vault = PrivacyVaultController.shared
        vault.reloadVaultFolders(lib: lib, libraryKey: libKey)
        let marked = vault.setFolderInVault(vaultRoot, inVault: true, lib: lib, libraryKey: libKey, isReadOnly: false)
        defer {
            _ = vault.setFolderInVault(vaultRoot, inVault: false, lib: lib, libraryKey: libKey, isReadOnly: false)
            vault.reloadVaultFolders(lib: nil, libraryKey: nil)
        }
        try E2EProbeUtil.expect(marked, "setFolderInVault failed")

        // 1. Descendant propagation: allVaultFolderIds MUST include both vaultRoot and nested vaultChild
        let allVaultIds = vault.allVaultFolderIds(folderTree: appState.folderTree, libraryKey: libKey)
        try E2EProbeUtil.expect(
            allVaultIds.contains(vaultRoot) && allVaultIds.contains(vaultChild) && !allVaultIds.contains(pubFolder),
            "allVaultFolderIds descendant resolution failed: \(allVaultIds)"
        )

        // 2. Strict zero-leak predicate: rejects deleted, vaultRoot, vaultChild, and multi-folder (pub + vaultChild)
        let allowPublic = CoreSpotlightIndexer.shouldIndexAsset(isDeleted: false, folders: [pubFolder], vaultFolderIds: allVaultIds)
        let denyDeleted = CoreSpotlightIndexer.shouldIndexAsset(isDeleted: true, folders: [pubFolder], vaultFolderIds: allVaultIds)
        let denyVaultRoot = CoreSpotlightIndexer.shouldIndexAsset(isDeleted: false, folders: [vaultRoot], vaultFolderIds: allVaultIds)
        let denyVaultChild = CoreSpotlightIndexer.shouldIndexAsset(isDeleted: false, folders: [vaultChild], vaultFolderIds: allVaultIds)
        let denyMultiFolder = CoreSpotlightIndexer.shouldIndexAsset(isDeleted: false, folders: [pubFolder, vaultChild], vaultFolderIds: allVaultIds)

        // 3. Searchable item identifier roundtrip & `isNoAI` privacy stripping
        let pubItemNormal = CoreSpotlightIndexer.buildSearchableItem(
            from: CoreSpotlightIndexer.AssetIndexInput(
                itemId: pubIds[0],
                libraryKey: libKey,
                libraryName: "SpotlightVault",
                title: "Public Poster",
                ext: "png",
                tags: ["brand"],
                folderNames: ["PublicDesign"],
                annotation: "Campaign hero",
                ocrText: "AUTUMN 2026",
                vlmCaption: "Neon editorial poster",
                vlmStyle: "bauhaus",
                vlmLighting: "softbox",
                vlmMood: "vibrant",
                vlmShadowTags: ["poster_shadow"],
                rating: 5,
                mtimeMs: Int64(Date().timeIntervalSince1970 * 1000),
                thumbPath: nil,
                originalPath: nil,
                isNoAI: false
            )
        )
        let pubItemNoAI = CoreSpotlightIndexer.buildSearchableItem(
            from: CoreSpotlightIndexer.AssetIndexInput(
                itemId: pubIds[0],
                libraryKey: libKey,
                libraryName: "SpotlightVault",
                title: "Public Poster",
                ext: "png",
                tags: ["brand"],
                folderNames: ["PublicDesign"],
                annotation: "Campaign hero",
                ocrText: "AUTUMN 2026",
                vlmCaption: "Secret VLM Caption",
                vlmStyle: "bauhaus",
                vlmLighting: "softbox",
                vlmMood: "vibrant",
                vlmShadowTags: ["secret_vlm_shadow"],
                rating: 5,
                mtimeMs: nil,
                thumbPath: nil,
                originalPath: nil,
                isNoAI: true
            )
        )

        let normalItem = try E2EProbeUtil.unwrap(pubItemNormal, "buildSearchableItem(normal) returned nil")
        let noAIItem = try E2EProbeUtil.unwrap(pubItemNoAI, "buildSearchableItem(isNoAI) returned nil")
        let parsedId = CoreSpotlightIndexer.parseSearchableIdentifier(normalItem.uniqueIdentifier)
        let expectedDomain = CoreSpotlightIndexer.domainIdentifier(forLibraryKey: libKey)
        let normalKeywords = Set(normalItem.attributeSet.keywords ?? [])
        let noAIKeywords = Set(noAIItem.attributeSet.keywords ?? [])
        let noAIText = noAIItem.attributeSet.textContent ?? ""

        let passed = allowPublic
            && !denyDeleted
            && !denyVaultRoot
            && !denyVaultChild
            && !denyMultiFolder
            && normalItem.domainIdentifier == expectedDomain
            && parsedId?.itemId == pubIds[0]
            && normalKeywords.contains("poster_shadow") && normalKeywords.contains("bauhaus")
            && !noAIKeywords.contains("secret_vlm_shadow") && !noAIKeywords.contains("bauhaus")
            && !noAIText.contains("Secret VLM Caption")

        return ProbeCaseOutcome(
            passed: passed,
            detail: passed
                ? "CoreSpotlight Private Vault zero-leak PASS: descendant vault + multi-folder denied, URI roundtrip ok, isNoAI strips VLM metadata"
                : "allowPub=\(allowPublic) denyDel=\(!denyDeleted) denyVR=\(!denyVaultRoot) denyVC=\(!denyVaultChild) denyMulti=\(!denyMultiFolder) parsed=\(String(describing: parsedId))",
            metrics: [
                "vault_folder_closure": allVaultIds.count,
            ]
        )
    }
}
#endif
