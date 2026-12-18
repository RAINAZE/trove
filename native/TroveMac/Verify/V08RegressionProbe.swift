#if TROVE_VERIFY
import AppKit
import CTroveFFI
import Foundation
import ImageIO
import UniformTypeIdentifiers

// MARK: - Suite: v08 (v0.8.0 GA Regression Probes)

@MainActor
func runV08RegressionSuite(tempRoot: URL) async -> [E2ECaseResult] {
    [
        await runV08BatchImportInPlaceZeroPollution(tempRoot: tempRoot),
        await runV08Fts5OcrNoShortCircuit(tempRoot: tempRoot),
        await runV08ReadOnlyReasonMessageDynamic(tempRoot: tempRoot),
        await runV08ExportV2AndColorProfileDefault(tempRoot: tempRoot),
        await runV08RawEmbeddedPreviewProbe(tempRoot: tempRoot),
        await runV08LastErrorJsonDiagnostics(tempRoot: tempRoot),
        await runV08LprojBilingualBundleIntegrity(tempRoot: tempRoot),
        await runV08TroveCliSmoke(tempRoot: tempRoot),
    ]
}

private func locateRepoRoot() -> URL? {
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

private func locateRustBinary(_ name: String) -> URL? {
    let fm = FileManager.default
    if name == "trove",
       let envPath = ProcessInfo.processInfo.environment["TROVE_CLI_BIN"]?.trimmingCharacters(in: .whitespacesAndNewlines),
       !envPath.isEmpty,
       fm.isExecutableFile(atPath: envPath)
    {
        return URL(fileURLWithPath: envPath)
    }
    #if arch(x86_64)
    let archTriple = "x86_64-apple-darwin"
    let buildRelSub = "native/TroveMac/.build/release-x86_64"
    #elseif arch(arm64)
    let archTriple = "aarch64-apple-darwin"
    let buildRelSub = "native/TroveMac/.build/release"
    #else
    let archTriple = ""
    let buildRelSub = "native/TroveMac/.build/release"
    #endif
    let root = locateRepoRoot()
    var candidates: [URL] = []
    if name == "trove" {
        if let root {
            if let app = E2EProbeUtil.appBundle(in: root) {
                candidates.append(app.appendingPathComponent("Contents/MacOS/trove"))
            }
            candidates.append(root.appendingPathComponent("dist/Trove.app/Contents/MacOS/trove"))
            candidates.append(root.appendingPathComponent("\(buildRelSub)/trove"))
        }
        if let exe = CommandLine.arguments.first, !exe.isEmpty {
            let dir = URL(fileURLWithPath: exe, isDirectory: false).deletingLastPathComponent()
            candidates.append(dir.appendingPathComponent("trove"))
        }
    }
    if let root {
        if !archTriple.isEmpty {
            candidates.append(root.appendingPathComponent("trove-rs/target/\(archTriple)/release/\(name)"))
        }
        candidates.append(root.appendingPathComponent("trove-rs/target/release/\(name)"))
        if !archTriple.isEmpty {
            candidates.append(root.appendingPathComponent("trove-rs/target/\(archTriple)/debug/\(name)"))
        }
        candidates.append(root.appendingPathComponent("trove-rs/target/debug/\(name)"))
    }
    for u in candidates where fm.isExecutableFile(atPath: u.path) {
        return u
    }
    return nil
}

private func runSubprocess(
    executable: URL,
    arguments: [String],
    stdinData: Data? = nil,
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
    let inPipe = Pipe()
    if stdinData != nil { proc.standardInput = inPipe }
    do {
        try proc.run()
    } catch {
        return (-1, "", "spawn failed: \(error.localizedDescription)")
    }
    if let stdinData {
        inPipe.fileHandleForWriting.write(stdinData)
        try? inPipe.fileHandleForWriting.close()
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

// MARK: - 1. BatchImportJob on In-Place folder (zero private file pollution)

@MainActor
private func runV08BatchImportInPlaceZeroPollution(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "v08", name: "v08_batch_import_inplace_zero_pollution") {
        let caseDir = tempRoot.appendingPathComponent("v08_batch_import_inplace", isDirectory: true)
        let userRoot = try E2EProbeUtil.makeTempDir("UserInPlacePhotos", under: caseDir)
        let dropDir = try E2EProbeUtil.makeTempDir("ExternalDrop", under: caseDir)
        let fm = FileManager.default

        let seed1 = userRoot.appendingPathComponent("seed_01.png")
        let drop1 = dropDir.appendingPathComponent("imported_a.png")
        let drop2 = dropDir.appendingPathComponent("SubShoot/imported_b.jpg")
        try E2EProbeUtil.expect(
            E2EProbeUtil.writeSyntheticImage(to: seed1, width: 96, height: 64, r: 40, g: 160, b: 220, type: .png)
                && E2EProbeUtil.writeSyntheticImage(to: drop1, width: 80, height: 80, r: 220, g: 80, b: 60, type: .png)
                && E2EProbeUtil.writeSyntheticImage(to: drop2, width: 120, height: 80, r: 70, g: 200, b: 90, type: .jpeg),
            "failed to setup synthetic images"
        )
        let lib = try E2EProbeUtil.unwrap(TroveLibraryHandle.openInPlace(rootDir: userRoot.path), "failed to open In-Place folder")

        let initialCount = lib.itemCount
        var finishedSnapshot: [String: Any]?
        let req: [String: Any] = [
            "paths": [drop1.path, dropDir.appendingPathComponent("SubShoot").path],
            "tags": ["v08_inplace"],
            "preserveHierarchy": true,
            "skipDuplicates": true,
        ]
        let job = try E2EProbeUtil.unwrap(
            TroveImportJobHandle(library: lib, request: req, journalDir: nil, onEvent: { _ in }),
            "TroveImportJobHandle start failed: \(TroveLibraryHandle.lastError()?.displayText ?? "nil")"
        )
        defer { job.close() }

        let done = await E2EProbeUtil.waitUntil(timeout: 8.0) {
            if let st = job.statusDict(), (st["done"] as? Bool) == true {
                finishedSnapshot = st
                return true
            }
            return false
        }

        let imported = (finishedSnapshot?["imported"] as? NSNumber)?.intValue ?? 0
        let failed = (finishedSnapshot?["failed"] as? NSNumber)?.intValue ?? -1
        let finalCount = lib.itemCount

        // Inspect entire UserInPlacePhotos tree for zero Trove private files
        var privateFiles: [String] = []
        if let enumerator = fm.enumerator(at: userRoot, includingPropertiesForKeys: nil) {
            while let obj = enumerator.nextObject() as? URL {
                let name = obj.lastPathComponent.lowercased()
                if name.hasSuffix(".sqlite") || name.hasSuffix(".sqlite-wal") || name.hasSuffix(".sqlite-shm")
                    || name.hasSuffix(".lock") || name == "metadata.json" || name == "manifest.json"
                    || name.hasPrefix(".trove") || name == ".stignore"
                {
                    privateFiles.append(obj.lastPathComponent)
                }
            }
        }

        let passed = done && imported == 2 && failed == 0 && initialCount == 1 && finalCount == 3 && privateFiles.isEmpty
        return ProbeCaseOutcome(
            passed: passed,
            detail: passed
                ? "BatchImportJob imported 2 files into In-Place root (1->3 items) with 0 private files inside user folder"
                : "done=\(done) imported=\(imported) failed=\(failed) count=\(initialCount)->\(finalCount) privateFiles=\(privateFiles)",
            metrics: ["initial_count": initialCount, "final_count": finalCount, "private_files": privateFiles.count]
        )
    }
}

// MARK: - 2. FTS5 + Persisted OCR does NOT short-circuit + <3 char CJK fallback + __count_only__

@MainActor
private func runV08Fts5OcrNoShortCircuit(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "v08", name: "v08_fts5_ocr_no_shortcircuit") {
        let caseDir = try E2EProbeUtil.makeTempDir("v08_fts5_ocr", under: tempRoot)
        let cacheDir = try E2EProbeUtil.makeTempDir("cache", under: caseDir)
        let libURL = try E2EProbeUtil.makeTempManagedLib(under: caseDir, name: "FtsOcr")

        let imgA = caseDir.appendingPathComponent("alpha_poster.png")
        let imgB = caseDir.appendingPathComponent("beta_sketch.png")
        try E2EProbeUtil.expect(
            E2EProbeUtil.writeSyntheticImage(to: imgA, width: 64, height: 64, r: 200, g: 60, b: 60, type: .png)
                && E2EProbeUtil.writeSyntheticImage(to: imgB, width: 64, height: 64, r: 60, g: 60, b: 200, type: .png),
            "failed to create synthetic PNGs"
        )
        let libSeed = try E2EProbeUtil.unwrap(TroveLibraryHandle(path: libURL.path, cacheDir: cacheDir.path), "failed to open temp .trovelib")

        let imp = libSeed.runAction(name: "import.files", params: ["paths": [imgA.path, imgB.path]], dryRun: false, journalDir: nil)
        try E2EProbeUtil.expect((imp?["status"] as? String) == "success", "import.files failed")
        let id0 = try E2EProbeUtil.unwrap(libSeed.itemId(itemIdx: 0), "missing id0")
        let id1 = try E2EProbeUtil.unwrap(libSeed.itemId(itemIdx: 1), "missing id1")

        // Persist OCR into SQLite `asset_ocr` AND build real FTS5 `fts_assets` table including `ocr_text`
        let dbPath = libURL.appendingPathComponent("catalog.sqlite").path
        let ftsSQL = """
        INSERT OR REPLACE INTO asset_ocr(asset_id, text, lang, updated_at_ms)
        VALUES ('\(id0)', 'QuantumNeonHorizon 设计规范', 'zh-Hans', 1700000000000),
               ('\(id1)', 'MinimalistTypography', 'en', 1700000000000);
        CREATE VIRTUAL TABLE IF NOT EXISTS fts_assets USING fts5(
            asset_id UNINDEXED, name, annotation, url, tags, ai_text, exif_text, ocr_text,
            tokenize = 'trigram'
        );
        DELETE FROM fts_assets;
        INSERT INTO fts_assets(asset_id, name, annotation, url, tags, ai_text, exif_text, ocr_text)
        SELECT a.id, a.name, a.annotation, a.url, '', '', '', COALESCE(o.text, '')
        FROM assets a LEFT JOIN asset_ocr o ON o.asset_id = a.id;
        """
        try E2EProbeUtil.expect(E2EProbeUtil.sqliteExec(dbPath: dbPath, sql: ftsSQL), "FTS5+OCR SQL setup failed")
        let lib = try E2EProbeUtil.unwrap(TroveLibraryHandle(path: libURL.path, cacheDir: cacheDir.path), "FTS5+OCR reopen failed")

        let qLongOcr = lib.runQueryV2(q: "QuantumNeonHorizon")?.total ?? -1
        let qCountOnly = lib.queryMatchCount(q: "QuantumNeonHorizon") ?? -1
        let qShortCjk = lib.runQueryV2(q: "设计")?.total ?? -1
        let qOrExpr = lib.runQueryV2(q: "QuantumNeonHorizon OR MinimalistTypography")?.total ?? -1

        // Runtime in-memory OCR injection must also hit without requiring SQLite reload
        _ = lib.setOCRMap([id1: "RuntimeOverlayToken"])
        let qOverlay = lib.runQueryV2(q: "RuntimeOverlayToken")?.total ?? -1

        let passed = qLongOcr == 1 && qCountOnly == 1 && qShortCjk == 1 && qOrExpr == 2 && qOverlay == 1
        return ProbeCaseOutcome(
            passed: passed,
            detail: passed
                ? "FTS5+OCR hit=1, __count_only__=1, 2-char CJK fallback=1, OR expr=2, runtime overlay=1"
                : "qLongOcr=\(qLongOcr) countOnly=\(qCountOnly) shortCjk=\(qShortCjk) orExpr=\(qOrExpr) overlay=\(qOverlay)",
            metrics: ["long_ocr": qLongOcr, "count_only": qCountOnly, "short_cjk": qShortCjk, "or_expr": qOrExpr]
        )
    }
}

// MARK: - 3. readOnlyReasonMessage dynamic differentiation across all 6 states (zh-Hans & en)

@MainActor
private func runV08ReadOnlyReasonMessageDynamic(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "v08", name: "v08_readonly_reason_message_dynamic") {
        let savedPref = TroveL10n.preference
        defer { TroveL10n.preference = savedPref }

        let st = AppState()
        st.isLiveUITestMode = true
        st.summary.storageWritable = false

        let leaseHost = "MacBook-Studio"
        let sampleLease = CloudSoftLeaseInfo(
            deviceId: "mac_peer_v08",
            hostName: leaseHost,
            appVersion: "0.8.0",
            pid: 12345,
            updatedAtMs: Int64(Date().timeIntervalSince1970 * 1000.0)
        )

        @MainActor func sampleSixStates() -> (
            conflict: String, hydrating: String, softLease: String,
            offline: String, eagle: String, perm: String, reasonsOk: Bool
        ) {
            st.hasSyncConflict = true
            st.isHydratingLibraryIndex = true
            st.cloudSoftLeasePeer = sampleLease
            st.isInPlaceOfflineReadOnly = true
            st.libraryKind = .eagleLegacy
            let rConflict = (st.activeReadOnlyReason == .syncConflict)
            let conflict = st.readOnlyReasonMessage

            st.hasSyncConflict = false
            st.isHydratingLibraryIndex = true
            st.cloudSoftLeasePeer = sampleLease
            st.isInPlaceOfflineReadOnly = true
            st.libraryKind = .troveManaged
            let rHydrating = (st.activeReadOnlyReason == .icloudIndexHydrating)
            let hydrating = st.readOnlyReasonMessage

            st.hasSyncConflict = false
            st.isHydratingLibraryIndex = false
            st.cloudSoftLeasePeer = sampleLease
            st.isInPlaceOfflineReadOnly = true
            st.libraryKind = .troveManaged
            let rLease = (st.activeReadOnlyReason == .icloudSoftLease(hostName: leaseHost))
            let softLease = st.readOnlyReasonMessage

            st.hasSyncConflict = false
            st.isHydratingLibraryIndex = false
            st.cloudSoftLeasePeer = nil
            st.isInPlaceOfflineReadOnly = true
            st.libraryKind = .inPlaceFolder
            let rOffline = (st.activeReadOnlyReason == .inPlaceOffline)
            let offline = st.readOnlyReasonMessage

            st.hasSyncConflict = false
            st.isHydratingLibraryIndex = false
            st.cloudSoftLeasePeer = nil
            st.isInPlaceOfflineReadOnly = false
            st.libraryKind = .eagleLegacy
            let rEagle = (st.activeReadOnlyReason == .eagleLocked)
            let eagle = st.readOnlyReasonMessage

            st.hasSyncConflict = false
            st.isHydratingLibraryIndex = false
            st.cloudSoftLeasePeer = nil
            st.isInPlaceOfflineReadOnly = false
            st.libraryKind = .troveManaged
            let rPerm = (st.activeReadOnlyReason == .permissionDenied)
            let perm = st.readOnlyReasonMessage

            return (conflict, hydrating, softLease, offline, eagle, perm, rConflict && rHydrating && rLease && rOffline && rEagle && rPerm)
        }

        TroveL10n.preference = .zhHans
        let zh = sampleSixStates()
        let zhDistinct = Set([zh.conflict, zh.hydrating, zh.softLease, zh.offline, zh.eagle, zh.perm]).count == 6
        let zhSemantic = zh.conflict.contains("冲突")
            && zh.hydrating.contains("iCloud") && zh.hydrating.contains("索引")
            && zh.softLease.contains(leaseHost) && (zh.softLease.contains("只读") || zh.softLease.contains("编辑"))
            && zh.offline.contains("离线")
            && zh.eagle.contains("Eagle")
            && zh.perm.contains("权限")

        TroveL10n.preference = .en
        let en = sampleSixStates()
        let enDistinct = Set([en.conflict, en.hydrating, en.softLease, en.offline, en.eagle, en.perm]).count == 6
        let enSemantic = en.conflict.lowercased().contains("conflict")
            && en.hydrating.lowercased().contains("icloud") && en.hydrating.lowercased().contains("index")
            && en.softLease.contains(leaseHost) && en.softLease.lowercased().contains("read-only")
            && en.offline.lowercased().contains("offline")
            && en.eagle.contains("Eagle")
            && en.perm.lowercased().contains("permission")

        let passed = zh.reasonsOk && en.reasonsOk && zhDistinct && zhSemantic && enDistinct && enSemantic
        return ProbeCaseOutcome(
            passed: passed,
            detail: passed
                ? "All 6 read-only causes (sync conflict / iCloud index hydrating / iCloud soft lease / In-Place offline / Eagle lock / permission) dynamically distinct in zh-Hans & en"
                : "reasonsOk=(zh:\(zh.reasonsOk),en:\(en.reasonsOk)) zhDistinct=\(zhDistinct) zhSemantic=\(zhSemantic) enDistinct=\(enDistinct) enSemantic=\(enSemantic)",
            metrics: ["zh_distinct": zhDistinct ? 6 : 0, "en_distinct": enDistinct ? 6 : 0]
        )
    }
}

// MARK: - 4. Export 2.0 (default preserve lossless copy + strip_metadata + P3 + template + VP8L WebP)

@MainActor
private func runV08ExportV2AndColorProfileDefault(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "v08", name: "v08_export_v2_options") {
        let caseDir = try E2EProbeUtil.makeTempDir("v08_export_v2", under: tempRoot)
        let outOrig = try E2EProbeUtil.makeTempDir("out_orig", under: caseDir)
        let outJpg = try E2EProbeUtil.makeTempDir("out_jpg", under: caseDir)
        let outWebp = try E2EProbeUtil.makeTempDir("out_webp", under: caseDir)
        let libURL = try E2EProbeUtil.makeTempManagedLib(under: caseDir, name: "ExportV2")

        let srcPng = caseDir.appendingPathComponent("studio_hero.png")
        try E2EProbeUtil.expect(
            E2EProbeUtil.writeSyntheticImage(to: srcPng, width: 160, height: 80, r: 210, g: 90, b: 40, type: .png),
            "setup failed"
        )
        let srcBytes = try Data(contentsOf: srcPng)
        let lib = try E2EProbeUtil.unwrap(
            TroveLibraryHandle(path: libURL.path, cacheDir: caseDir.appendingPathComponent("cache").path),
            "setup failed"
        )

        let imp = lib.runAction(name: "import.files", params: ["paths": [srcPng.path]], dryRun: false, journalDir: nil)
        try E2EProbeUtil.expect((imp?["status"] as? String) == "success", "seed import failed")
        let iid = try E2EProbeUtil.unwrap(lib.itemId(itemIdx: 0), "seed import failed")

        // A) Pure original copy with default colorProfile="preserve" -> byte-identical fast path
        let reqOrig = ExportTransformRequest(outDir: outOrig, format: .original, colorProfile: "preserve")
        let resOrig = TroveLibraryHandle.parseExportTransformResult(from: lib.exportTransform(ids: [iid], request: reqOrig))
        let origFile = resOrig?.files.first ?? ""
        let origBytes = (try? Data(contentsOf: URL(fileURLWithPath: origFile))) ?? Data()
        let origByteExact = (resOrig?.exportedCount == 1) && (resOrig?.items.first?.mode == "original") && (origBytes == srcBytes)

        // B) JPEG + maxSize=80 + stripMetadata=true + colorProfile="p3" + filenameTemplate
        let reqJpg = ExportTransformRequest(
            outDir: outJpg, format: .jpeg, maxSize: 80, quality: 86,
            preserveFolders: false, stripMetadata: true, colorProfile: "p3",
            keepOriginalFormatOnResize: false, filenameTemplate: "{name}_{seq}_{w}x{h}"
        )
        let resJpg = TroveLibraryHandle.parseExportTransformResult(from: lib.exportTransform(ids: [iid], request: reqJpg))
        let jpgFile = resJpg?.files.first ?? ""
        let jpgName = URL(fileURLWithPath: jpgFile).lastPathComponent
        let jpgDims = MediaImageDecoder.probeOrientedPixelSize(atPath: jpgFile)
        let jpgOk = (resJpg?.exportedCount == 1)
            && jpgName.contains("studio_hero_001_160x80")
            && jpgName.hasSuffix(".jpg")
            && Int(jpgDims?.width ?? 0) == 80 && Int(jpgDims?.height ?? 0) == 40

        // C) WebP compressed VP8L resize to 80x40
        let reqWebp = ExportTransformRequest(outDir: outWebp, format: .webp, maxSize: 80, quality: 85)
        let resWebp = TroveLibraryHandle.parseExportTransformResult(from: lib.exportTransform(ids: [iid], request: reqWebp))
        let webpFile = resWebp?.files.first ?? ""
        let webpBytes = (try? Data(contentsOf: URL(fileURLWithPath: webpFile))) ?? Data()
        let webpHeaderOk = webpBytes.count > 16
            && String(data: webpBytes.prefix(4), encoding: .ascii) == "RIFF"
            && String(data: webpBytes[8..<12], encoding: .ascii) == "WEBP"
        let webpDims = MediaImageDecoder.probeOrientedPixelSize(atPath: webpFile)
        let webpOk = (resWebp?.exportedCount == 1) && webpHeaderOk
            && Int(webpDims?.width ?? 0) == 80 && Int(webpDims?.height ?? 0) == 40

        let passed = origByteExact && jpgOk && webpOk
        return ProbeCaseOutcome(
            passed: passed,
            detail: passed
                ? "Export 2.0 passed: preserve byte-exact original, P3 JPEG template (\(jpgName) 80x40), VP8L WebP (\(webpBytes.count)B 80x40)"
                : "origByteExact=\(origByteExact) jpgOk=\(jpgOk) (name=\(jpgName) dims=\(String(describing: jpgDims))) webpOk=\(webpOk)",
            metrics: ["webp_bytes": webpBytes.count]
        )
    }
}

// MARK: - 5. RAW embedded JPEG preview offset probing & decoding

@MainActor
private func runV08RawEmbeddedPreviewProbe(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "v08", name: "v08_raw_embedded_preview_probe") {
        let caseDir = try E2EProbeUtil.makeTempDir("v08_raw_preview", under: tempRoot)
        let libURL = try E2EProbeUtil.makeTempManagedLib(under: caseDir, name: "RawPreview")
        let rafURL = caseDir.appendingPathComponent("fuji_sample.raf")

        let jpgData = try E2EProbeUtil.unwrap(
            E2EProbeUtil.encodeImageData(width: 160, height: 120, r: 45, g: 135, b: 225, type: .jpeg),
            "setup failed"
        )

        // Build real Fuji RAF header (160B) with big-endian embedded JPEG offset & length
        var rafData = Data(count: 160)
        rafData.replaceSubrange(0..<16, with: Data("FUJIFILMCCD-RAW ".utf8))
        var offAndLen = Data()
        offAndLen.appendBE(UInt32(160))
        offAndLen.appendBE(UInt32(jpgData.count))
        rafData.replaceSubrange(84..<92, with: offAndLen)
        rafData.append(jpgData)
        try? rafData.write(to: rafURL, options: .atomic)

        let lib = try E2EProbeUtil.unwrap(
            TroveLibraryHandle(path: libURL.path, cacheDir: caseDir.appendingPathComponent("cache").path),
            "failed to open RawPreview.trovelib"
        )
        let imp = lib.runAction(name: "import.files", params: ["paths": [rafURL.path]], dryRun: false, journalDir: nil)
        try E2EProbeUtil.expect((imp?["status"] as? String) == "success", "RAF import failed")
        let qh = try E2EProbeUtil.unwrap(lib.runQueryV2(sort: "btime_desc"), "RAF query failed")
        let layV4 = try E2EProbeUtil.unwrap(
            lib.computeLayoutV4(
                query: qh, viewportWidth: 1200, cardWidth: 220, gapX: 12, gapY: 14,
                captionHeight: 0, padX: 16, padTop: 14, padBottom: 24, mode: .masonry
            ),
            "RAF V4 layout failed"
        )
        let rect = try E2EProbeUtil.unwrap(layV4.rectV4(at: 0), "RAF rectV4 missing")
        let origPath = try E2EProbeUtil.unwrap(lib.originalPath(itemIdx: 0), "RAF originalPath missing")

        // Verify SQLite recorded raw_preview_offset / raw_preview_len
        let dbPath = libURL.appendingPathComponent("catalog.sqlite").path
        let dbOff = E2EProbeUtil.sqliteScalarInt64(dbPath: dbPath, sql: "SELECT COALESCE(raw_preview_offset, -1) FROM assets LIMIT 1;") ?? -1
        let dbLen = E2EProbeUtil.sqliteScalarInt64(dbPath: dbPath, sql: "SELECT COALESCE(raw_preview_len, -1) FROM assets LIMIT 1;") ?? -1

        // Decode embedded JPEG directly from recorded byte slice
        var decodedW = 0
        var decodedH = 0
        if dbOff >= 0 && dbLen > 0, let fh = FileHandle(forReadingAtPath: origPath) {
            defer { try? fh.close() }
            try? fh.seek(toOffset: UInt64(dbOff))
            if let slice = try? fh.read(upToCount: Int(dbLen)),
               let src = CGImageSourceCreateWithData(slice as CFData, nil),
               let cg = CGImageSourceCreateImageAtIndex(src, 0, nil)
            {
                decodedW = cg.width
                decodedH = cg.height
            }
        }

        let isRawFlag = (rect.media_flags & TroveMediaFlags.raw) != 0
        let extName = TroveExtCodeTable.uppercasedExt(for: rect.ext_code) ?? ""
        let passed = isRawFlag
            && MediaImageDecoder.isRAWExt("raf")
            && extName == "RAF"
            && dbOff == 160
            && Int(dbLen) == jpgData.count
            && decodedW == 160 && decodedH == 120
        return ProbeCaseOutcome(
            passed: passed,
            detail: passed
                ? "RAF probed: media_flags=RAW, ext=\(extName), preview slice=(\(dbOff), \(dbLen)B), decoded=\(decodedW)x\(decodedH)"
                : "isRawFlag=\(isRawFlag) ext=\(extName) dbOff=\(dbOff) dbLen=\(dbLen) expectedLen=\(jpgData.count) decoded=\(decodedW)x\(decodedH)",
            metrics: ["preview_offset": dbOff, "preview_len": dbLen, "decoded_w": decodedW, "decoded_h": decodedH]
        )
    }
}

// MARK: - 6. trove_last_error_json structured thread-local diagnostics

@MainActor
private func runV08LastErrorJsonDiagnostics(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "v08", name: "v08_last_error_json_diagnostics") {
        let bogusPath = tempRoot.appendingPathComponent("does_not_exist_\(UUID().uuidString).trovelib").path
        let failedHandle = TroveLibraryHandle(path: bogusPath, cacheDir: nil)
        let err = TroveLibraryHandle.lastError()

        let passed = (failedHandle == nil) && (err != nil) && !(err?.code.isEmpty ?? true) && !(err?.message.isEmpty ?? true)
        return ProbeCaseOutcome(
            passed: passed,
            detail: passed
                ? "trove_last_error_json captured code=\(err!.code), message=\(err!.message)"
                : "failedHandleNil=\(failedHandle == nil) err=\(String(describing: err))",
            metrics: ["code": err?.code ?? ""]
        )
    }
}

// MARK: - 7. .lproj bilingual localization source & app bundle integrity

@MainActor
private func runV08LprojBilingualBundleIntegrity(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "v08", name: "v08_lproj_bilingual_bundle_integrity") {
        let savedPref = TroveL10n.preference
        defer { TroveL10n.preference = savedPref }

        let root = try E2EProbeUtil.unwrap(locateRepoRoot(), "could not locate repository root")
        let enSrc = root.appendingPathComponent("native/TroveMac/.build/lproj/en.lproj/Localizable.strings")
        let zhSrc = root.appendingPathComponent("native/TroveMac/.build/lproj/zh-Hans.lproj/Localizable.strings")
        let enDict = try E2EProbeUtil.unwrap(NSDictionary(contentsOf: enSrc) as? [String: String], "failed to parse source en.lproj / zh-Hans.lproj Localizable.strings")
        let zhDict = try E2EProbeUtil.unwrap(NSDictionary(contentsOf: zhSrc) as? [String: String], "failed to parse source en.lproj / zh-Hans.lproj Localizable.strings")

        let enKeys = Set(enDict.keys)
        let zhKeys = Set(zhDict.keys)
        let missingInEn = zhKeys.subtracting(enKeys)
        let missingInZh = enKeys.subtracting(zhKeys)

        let appURL = E2EProbeUtil.appBundle(in: root)
        let appBundledChecked = appURL != nil
        var appBundledOk = true
        if let appURL {
            let appRes = appURL.appendingPathComponent("Contents/Resources", isDirectory: true)
            let enApp = appRes.appendingPathComponent("en.lproj/Localizable.strings")
            let zhApp = appRes.appendingPathComponent("zh-Hans.lproj/Localizable.strings")
            if let eA = NSDictionary(contentsOf: enApp) as? [String: String],
               let zA = NSDictionary(contentsOf: zhApp) as? [String: String]
            {
                appBundledOk = (Set(eA.keys) == enKeys) && (Set(zA.keys) == zhKeys)
            } else {
                appBundledOk = false
            }
        }

        TroveL10n.preference = .zhHans
        let zhTerm = TroveL10n.termSurvey
        TroveL10n.preference = .en
        let enTerm = TroveL10n.termSurvey
        let runtimeSwitchOk = !zhTerm.isEmpty && !enTerm.isEmpty && zhTerm != enTerm

        let passed = !enKeys.isEmpty && missingInEn.isEmpty && missingInZh.isEmpty && appBundledOk && runtimeSwitchOk
        return ProbeCaseOutcome(
            passed: passed,
            detail: passed
                ? "Bilingual .lproj verified: en=\(enKeys.count), zh-Hans=\(zhKeys.count), missing=0, appBundleChecked=\(appBundledChecked), runtimeSwitch=\(zhTerm)/\(enTerm)"
                : "en=\(enKeys.count) zh=\(zhKeys.count) missingEn=\(missingInEn.count) missingZh=\(missingInZh.count) appBundledOk=\(appBundledOk) app=\(appURL?.path ?? "-") runtimeSwitch=\(runtimeSwitchOk)",
            metrics: ["en_keys": enKeys.count, "zh_keys": zhKeys.count, "app_bundled_checked": appBundledChecked ? 1 : 0]
        )
    }
}

// MARK: - 8. Unified `trove` CLI smoke test (version / import / search / health / pack / unpack --inspect)

@MainActor
private func runV08TroveCliSmoke(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "v08", name: "v08_trove_cli_smoke") {
        let cliBin = try E2EProbeUtil.unwrap(
            locateRustBinary("trove"),
            "trove CLI binary not found in dist/TroveNative.app/Contents/MacOS/trove, native/TroveMac/.build/release/trove, or trove-rs/target/{release,debug}"
        )

        let caseDir = try E2EProbeUtil.makeTempDir("v08_cli_smoke", under: tempRoot)
        let libURL = try E2EProbeUtil.makeTempManagedLib(under: caseDir, name: "CliSmoke")
        let imgURL = caseDir.appendingPathComponent("cli_sample.png")
        let packURL = caseDir.appendingPathComponent("CliSmoke.trovepack")

        try E2EProbeUtil.expect(
            E2EProbeUtil.writeSyntheticImage(to: imgURL, width: 64, height: 48, r: 90, g: 180, b: 120, type: .png),
            "setup failed"
        )

        let rVer = runSubprocess(executable: cliBin, arguments: ["--version"])
        let rImp = runSubprocess(executable: cliBin, arguments: ["import", libURL.path, imgURL.path, "--tags", "CliTag", "--json"])
        let rSearch = runSubprocess(executable: cliBin, arguments: ["search", libURL.path, "--tag", "CliTag", "--json"])
        let rHealth = runSubprocess(executable: cliBin, arguments: ["health", libURL.path, "--json"])
        let rPack = runSubprocess(executable: cliBin, arguments: ["pack", "--from", libURL.path, "--to", packURL.path, "--json"])
        let rInspect = runSubprocess(executable: cliBin, arguments: ["unpack", "--from", packURL.path, "--inspect", "--json"])

        func parseJSON(_ s: String) -> [String: Any]? {
            s.data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
        }
        let searchTotal = (parseJSON(rSearch.stdout)?["total"] as? NSNumber)?.intValue ?? -1
        let healthOk = (parseJSON(rHealth.stdout)?["ok"] as? Bool) ?? false
        let inspectItems = (parseJSON(rInspect.stdout)?["itemCount"] as? NSNumber)?.intValue ?? -1

        let passed = rVer.exitCode == 0 && !rVer.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && rImp.exitCode == 0
            && rSearch.exitCode == 0 && searchTotal == 1
            && rHealth.exitCode == 0 && healthOk
            && rPack.exitCode == 0 && FileManager.default.fileExists(atPath: packURL.path)
            && rInspect.exitCode == 0 && inspectItems == 1
        return ProbeCaseOutcome(
            passed: passed,
            detail: passed
                ? "trove CLI smoke PASS (\(rVer.stdout.trimmingCharacters(in: .whitespacesAndNewlines))): import->search(1)->health(ok)->pack->unpack --inspect(1)"
                : "ver=\(rVer.exitCode) imp=\(rImp.exitCode) search=\(rSearch.exitCode)(total=\(searchTotal)) health=\(rHealth.exitCode)(\(healthOk)) pack=\(rPack.exitCode) inspect=\(rInspect.exitCode)(\(inspectItems)) err=\(rImp.stderr)\(rPack.stderr)",
            metrics: ["search_total": searchTotal, "pack_items": inspectItems]
        )
    }
}
#endif
