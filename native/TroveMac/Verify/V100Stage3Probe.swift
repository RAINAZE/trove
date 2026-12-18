#if TROVE_VERIFY
import AppKit
import CommonCrypto
import CTroveFFI
import Foundation
import SQLite3
import UniformTypeIdentifiers

// MARK: - Suite: v100_s3 (Trove v1.0.0 Stage 3 Bus/PIN, OCap Sandbox, CLI 1.0, XMP 3.0/DTCG, Demo/CanonicalURI & Ecosystem)

@MainActor
func runV100Stage3RegressionSuite(tempRoot: URL) async -> [E2ECaseResult] {
    [
        await runV100S3UDSBusAndPINPairing(tempRoot: tempRoot),
        await runV100S3OCapAgentSandboxApproveAndUndo(tempRoot: tempRoot),
        await runV100S3CLI10ResolveRefsMountPrivacy(tempRoot: tempRoot),
        await runV100S3XMPv3AndDTCGTokensExport(tempRoot: tempRoot),
        await runV100S3DemoLibrary24ItemsAndCanonicalURI(tempRoot: tempRoot),
        await runV100S3ScriptingAndHaptics(tempRoot: tempRoot),
    ]
}

// MARK: - Private Deterministic Helpers

private func v100s3SHA256Data(_ data: Data) -> Data {
    var digest = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
    data.withUnsafeBytes { raw in
        _ = CC_SHA256(raw.baseAddress, CC_LONG(data.count), &digest)
    }
    return Data(digest)
}

private func v100s3Hex(_ data: Data) -> String {
    data.map { String(format: "%02x", $0) }.joined()
}

private func v100s3RepoRootURL() -> URL {
    // Walk up from this probe file (`native/TroveMac/Verify/V100Stage3Probe.swift`) -> repo root.
    let probeFile = URL(fileURLWithPath: #filePath).standardizedFileURL
    let candidate = probeFile
        .deletingLastPathComponent() // Verify
        .deletingLastPathComponent() // TroveMac
        .deletingLastPathComponent() // native
        .deletingLastPathComponent() // repo root
    if FileManager.default.fileExists(atPath: candidate.appendingPathComponent("trove-rs/Cargo.toml").path) {
        return candidate
    }
    return URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
}

private func v100s3CheckCanonicalURIs() throws {
    struct Sample: Decodable {
        let libraryId: String?
        let id: String
        let sha256: String?
        let uri: String
    }
    let path = v100s3RepoRootURL().appendingPathComponent("tools/fixtures/canonical-uri.json")
    let samples = try JSONDecoder().decode([Sample].self, from: Data(contentsOf: path))
    try E2EProbeUtil.expect(!samples.isEmpty, "missing canonical URI fixtures")
    for sample in samples {
        let uri = TroveCanonicalURI.buildString(
            libraryId: sample.libraryId, assetId: sample.id, sha256Hex: sample.sha256
        )
        try E2EProbeUtil.expect(uri == sample.uri, "canonical URI mismatch for \(sample.id): \(uri)")
        guard !uri.isEmpty else { continue }
        let parsed = URL(string: uri).flatMap(TroveCanonicalURI.parse)
        let library = sample.libraryId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        try E2EProbeUtil.expect(
            parsed?.libraryId == (library.isEmpty ? nil : library)
                && parsed?.assetId == sample.id.trimmingCharacters(in: .whitespacesAndNewlines)
                && parsed?.sha256Prefix == TroveCanonicalURI.sanitizedHexPrefix(sample.sha256, maxLength: 16),
            "canonical URI did not round-trip: \(uri)"
        )
    }
}

private struct V100S3CLIResult {
    let exitCode: Int32
    let stdout: String
    let stderr: String

    var jsonDict: [String: Any]? {
        guard let d = stdout.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: d)) as? [String: Any]
    }
}

private func v100s3RunProcess(
    executablePath: String,
    arguments: [String],
    stdinText: String? = nil,
    extraEnv: [String: String] = [:]
) -> V100S3CLIResult {
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: executablePath)
    proc.arguments = arguments
    var env = ProcessInfo.processInfo.environment
    for (k, v) in extraEnv { env[k] = v }
    proc.environment = env

    let inPipe = Pipe()
    let outPipe = Pipe()
    let errPipe = Pipe()
    proc.standardInput = inPipe
    proc.standardOutput = outPipe
    proc.standardError = errPipe

    do {
        try proc.run()
    } catch {
        return V100S3CLIResult(exitCode: -1, stdout: "", stderr: "spawn error: \(error)")
    }

    var outData = Data()
    var errData = Data()
    let group = DispatchGroup()
    group.enter()
    DispatchQueue.global(qos: .userInitiated).async {
        outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        group.leave()
    }
    group.enter()
    DispatchQueue.global(qos: .utility).async {
        errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        group.leave()
    }

    if let stdinText, let data = stdinText.data(using: .utf8) {
        inPipe.fileHandleForWriting.write(data)
    }
    try? inPipe.fileHandleForWriting.close()

    proc.waitUntilExit()
    group.wait()

    return V100S3CLIResult(
        exitCode: proc.terminationStatus,
        stdout: String(data: outData, encoding: .utf8) ?? "",
        stderr: String(data: errData, encoding: .utf8) ?? ""
    )
}

private func v100s3ResolveCLIBinaryURL() -> (url: URL, isThinLauncher: Bool)? {
    let fm = FileManager.default
    func makeResult(_ url: URL) -> (url: URL, isThinLauncher: Bool) {
        let sizeBytes = (try? fm.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
        return (url, sizeBytes > 0 && sizeBytes < 262_144)
    }
    if let envPath = ProcessInfo.processInfo.environment["TROVE_CLI_BIN"]?.trimmingCharacters(in: .whitespacesAndNewlines),
       !envPath.isEmpty,
       fm.isExecutableFile(atPath: envPath)
    {
        return makeResult(URL(fileURLWithPath: envPath))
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
    let root = v100s3RepoRootURL()
    var candidates: [URL] = []
    #if arch(x86_64)
    candidates.append(root.appendingPathComponent("dist/x86_64/TroveNative.app/Contents/MacOS/trove"))
    candidates.append(root.appendingPathComponent("\(buildRelSub)/trove"))
    #endif
    candidates.append(root.appendingPathComponent("dist/TroveNative.app/Contents/MacOS/trove"))
    candidates.append(root.appendingPathComponent("dist/Trove.app/Contents/MacOS/trove"))
    candidates.append(root.appendingPathComponent("\(buildRelSub)/trove"))
    if let exe = CommandLine.arguments.first, !exe.isEmpty {
        let dir = URL(fileURLWithPath: exe, isDirectory: false).deletingLastPathComponent()
        candidates.append(dir.appendingPathComponent("trove"))
    }
    if !archTriple.isEmpty {
        candidates.append(root.appendingPathComponent("trove-rs/target/\(archTriple)/release/trove"))
    }
    candidates.append(root.appendingPathComponent("trove-rs/target/release/trove"))
    if !archTriple.isEmpty {
        candidates.append(root.appendingPathComponent("trove-rs/target/\(archTriple)/debug/trove"))
    }
    candidates.append(root.appendingPathComponent("trove-rs/target/debug/trove"))
    for u in candidates where fm.isExecutableFile(atPath: u.path) {
        return makeResult(u)
    }
    return nil
}

private func v100s3SetAssetSHA256Blob(dbPath: String, assetId: String, sha256: Data) -> Bool {
    guard sha256.count == 32 else { return false }
    var db: OpaquePointer?
    guard sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let db else {
        if let db { sqlite3_close(db) }
        return false
    }
    defer { sqlite3_close(db) }
    var stmt: OpaquePointer?
    let sql = "UPDATE assets SET content_sha256 = ?1 WHERE id = ?2;"
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return false }
    defer { sqlite3_finalize(stmt) }
    let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    _ = sha256.withUnsafeBytes { raw in
        sqlite3_bind_blob(stmt, 1, raw.baseAddress, Int32(sha256.count), transient)
    }
    _ = assetId.withCString { cstr in
        sqlite3_bind_text(stmt, 2, cstr, -1, transient)
    }
    return sqlite3_step(stmt) == SQLITE_DONE
}

// MARK: - Case 1: UDS Bus (`0o600` trove-bus.sock) + 6-Digit One-Time PIN Pairing (0 CORS)

@MainActor
private func runV100S3UDSBusAndPINPairing(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "v100_s3", name: "v100_s3_uds_bus_and_pin_pairing") {
        let caseDir = try E2EProbeUtil.makeTempDir("v100_s3_uds_pin", under: tempRoot)
        let libURL = try E2EProbeUtil.makeTempManagedLib(under: caseDir, name: "BusPinLib")

        let imgURL = caseDir.appendingPathComponent("pin_probe_poster.png")
        try E2EProbeUtil.expect(
            E2EProbeUtil.writeSyntheticImage(to: imgURL, width: 96, height: 96, r: 225, g: 85, b: 55, type: .png),
            "failed creating test PNG"
        )

        let (appState, _) = try await E2EProbeUtil.openManagedAppState(at: libURL, timeout: 5.0)
        defer {
            appState.ingestManager.setTokenRequired(false)
            appState.ingestManager.shutdown()
            appState.libraryWatcher?.stop()
        }

        let importedIds = E2EProbeUtil.importFiles([imgURL.path], into: appState)
        try E2EProbeUtil.expect(importedIds.count == 1, "expected 1 imported item, got \(importedIds.count)")

        // Require X-Trove-Token before starting embedded loopback HTTP + UDS bus
        appState.ingestManager.setTokenRequired(true)
        let started = appState.ingestManager.startHTTPServer(preferredPort: 0, fallbackSpan: 0, authToken: nil)
        let port = appState.ingestManager.activePort
        try E2EProbeUtil.expect(started && port > 0, "failed starting HTTP+UDS runtime (started=\(started) port=\(port))")

        // 1. Verify `trove-bus.sock` is active, is a Unix socket, and has strict `0o600` POSIX permissions
        let snap0 = try E2EProbeUtil.unwrap(appState.ingestManager.statusSnapshot(), "missing ingest statusSnapshot")
        let root0 = (snap0["data"] as? [String: Any]) ?? snap0
        let busDict = root0["bus"] as? [String: Any]
        let busRunning = (busDict?["running"] as? Bool) == true
        let socketPath = (busDict?["socketPath"] as? String) ?? ""
        let fm = FileManager.default
        let sockAttrs = (try? fm.attributesOfItem(atPath: socketPath)) ?? [:]
        let sockType = sockAttrs[.type] as? FileAttributeType
        let sockPerms = (sockAttrs[.posixPermissions] as? NSNumber)?.intValue ?? -1
        let udsOk = busRunning
            && socketPath.hasSuffix("trove-bus.sock")
            && sockType == .typeSocket
            && sockPerms == 0o600
        try E2EProbeUtil.expect(
            udsOk,
            "UDS bus invariant failed: running=\(busRunning) path=\(socketPath) type=\(String(describing: sockType)) perms=0o\(String(sockPerms, radix: 8))"
        )

        // 2. Request 6-digit PIN via `POST /api/pair/request` (must NOT echo PIN over HTTP, zero CORS)
        let reqBody = Data(#"{"client":"v100-s3-probe"}"#.utf8)
        let reqHeaders: [(String, String)] = [
            ("Content-Type", "application/json"),
            ("Origin", "chrome-extension://aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"),
            ("Sec-Fetch-Site", "none"),
        ]
        let reqResp = verifySendRawHTTP(port: port, method: "POST", path: "/api/pair/request", headers: reqHeaders, body: reqBody)
        let reqData = (reqResp?.jsonDict?["data"] as? [String: Any]) ?? [:]
        let reqRequested = (reqData["requested"] as? Bool) == true
        let reqTTL = (reqData["ttlSeconds"] as? NSNumber)?.intValue ?? 0
        let reqZeroCors = reqResp?.headers["access-control-allow-origin"] == nil

        // Read 6-digit PIN strictly in-process via `trove_ingest_status_json`
        let snap1 = try E2EProbeUtil.unwrap(appState.ingestManager.statusSnapshot(), "missing statusSnapshot after pair/request")
        let root1 = (snap1["data"] as? [String: Any]) ?? snap1
        let pairingDict = root1["pairing"] as? [String: Any]
        let pinActive = (pairingDict?["active"] as? Bool) == true
        let issuedPin = (pairingDict?["pin"] as? String) ?? ""
        let pinIs6Digits = issuedPin.count == 6 && issuedPin.allSatisfy(\.isASCII) && issuedPin.allSatisfy(\.isNumber)
        let httpDidNotEchoPin = !(reqResp?.bodyString.contains(issuedPin) ?? true)
        try E2EProbeUtil.expect(
            reqResp?.statusCode == 200 && reqRequested && reqTTL == 120 && reqZeroCors
                && pinActive && pinIs6Digits && httpDidNotEchoPin,
            "PIN request invariant failed: status=\(reqResp?.statusCode ?? -1) req=\(reqRequested) ttl=\(reqTTL) zeroCors=\(reqZeroCors) active=\(pinActive) pinLen=\(issuedPin.count) noEcho=\(httpDidNotEchoPin)"
        )

        // 3. Wrong 6-digit PIN MUST be rejected with 401 and zero CORS
        let wrongPin = issuedPin == "000000" ? "999999" : "000000"
        let badExResp = verifySendRawHTTP(
            port: port,
            method: "POST",
            path: "/api/pair/exchange",
            headers: reqHeaders,
            body: Data("{\"pin\":\"\(wrongPin)\"}".utf8)
        )
        let wrongPinRejected = badExResp?.statusCode == 401 && badExResp?.headers["access-control-allow-origin"] == nil

        // 4. Correct 6-digit PIN exchanges once for `X-Trove-Token`, zero CORS
        let okExResp = verifySendRawHTTP(
            port: port,
            method: "POST",
            path: "/api/pair/exchange",
            headers: reqHeaders,
            body: Data("{\"pin\":\"\(issuedPin)\"}".utf8)
        )
        let okExData = (okExResp?.jsonDict?["data"] as? [String: Any]) ?? [:]
        let exchangedToken = (okExData["token"] as? String) ?? ""
        let pairedFlag = (okExData["paired"] as? Bool) == true
        let tokenHeaderName = (okExData["tokenHeader"] as? String) ?? ""
        let exchangeOk = okExResp?.statusCode == 200
            && pairedFlag
            && !exchangedToken.isEmpty
            && tokenHeaderName == "X-Trove-Token"
            && okExResp?.headers["access-control-allow-origin"] == nil

        // 5. Replaying the same PIN MUST fail (one-time consumption) -> 401
        let replayResp = verifySendRawHTTP(
            port: port,
            method: "POST",
            path: "/api/pair/exchange",
            headers: reqHeaders,
            body: Data("{\"pin\":\"\(issuedPin)\"}".utf8)
        )
        let replayRejected = replayResp?.statusCode == 401 && replayResp?.headers["access-control-allow-origin"] == nil

        // 6. Exchanged token unlocks `/api/library` and `/api/v1/similar` (zero CORS); missing token -> 401
        // Execute HTTP requests off MainActor so `/api/v1/similar`'s semantic bridge can hop onto MainActor cleanly.
        let (unauthLib, authLib, simResp) = await Task.detached(priority: .userInitiated) {
            let u = verifySendRawHTTP(port: port, method: "GET", path: "/api/library")
            let a = verifySendRawHTTP(port: port, method: "GET", path: "/api/library", headers: [("X-Trove-Token", exchangedToken)])
            let s = verifySendRawHTTP(
                port: port,
                method: "POST",
                path: "/api/v1/similar",
                headers: [("Content-Type", "application/json"), ("X-Trove-Token", exchangedToken)],
                body: Data(#"{"title":"pin_probe_poster","limit":5}"#.utf8),
                timeoutSec: 10
            )
            return (u, a, s)
        }.value
        let simData = (simResp?.jsonDict?["data"] as? [String: Any]) ?? [:]
        let simHasMatches = (simData["matches"] as? [[String: Any]]) != nil
        let tokenUsageOk = unauthLib?.statusCode == 401
            && authLib?.statusCode == 200
            && simResp?.statusCode == 200
            && simHasMatches
            && simResp?.headers["access-control-allow-origin"] == nil

        let passed = udsOk && wrongPinRejected && exchangeOk && replayRejected && tokenUsageOk
        return ProbeCaseOutcome(
            passed: passed,
            detail: passed
                ? "trove-bus.sock perms=0o600, 6-digit PIN no-HTTP-echo + wrong-PIN 401 + 1-time exchange + replay 401 + /api/v1/similar 200 + 0 CORS"
                : "uds=\(udsOk) wrong401=\(wrongPinRejected)(\(badExResp?.statusCode ?? -1)) exOk=\(exchangeOk)(\(okExResp?.statusCode ?? -1)) replay401=\(replayRejected)(\(replayResp?.statusCode ?? -1)) tokUse=\(tokenUsageOk)(unauth=\(unauthLib?.statusCode ?? -1),lib=\(authLib?.statusCode ?? -1),sim=\(simResp?.statusCode ?? -1))",
            metrics: ["bound_port": Int(port), "uds_perms_octal": 600]
        )
    }
}

// MARK: - Case 2: OCap Agent Sandbox (`STATE_DIR/agent-sandbox/`) + Single Atomic `undo_log` Approve & Undo

@MainActor
private func runV100S3OCapAgentSandboxApproveAndUndo(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "v100_s3", name: "v100_s3_ocap_agent_sandbox_approve_and_undo") {
        let caseDir = try E2EProbeUtil.makeTempDir("v100_s3_ocap_sandbox", under: tempRoot)
        let libURL = try E2EProbeUtil.makeTempManagedLib(under: caseDir, name: "OCapSandboxLib")
        let stateDir = TrovePaths.stateRoot()
        let fm = FileManager.default

        let img1 = caseDir.appendingPathComponent("hero_one.png")
        let img2 = caseDir.appendingPathComponent("hero_two.png")
        try E2EProbeUtil.expect(
            E2EProbeUtil.writeSyntheticImage(to: img1, width: 64, height: 64, r: 215, g: 120, b: 60, type: .png)
                && E2EProbeUtil.writeSyntheticImage(to: img2, width: 64, height: 64, r: 60, g: 140, b: 220, type: .png),
            "failed generating OCap test images"
        )

        let (appState, lib) = try await E2EProbeUtil.openManagedAppState(at: libURL, timeout: 5.0)
        defer {
            appState.ingestManager.shutdown()
            appState.libraryWatcher?.stop()
        }

        let ids = E2EProbeUtil.importFiles([img1.path, img2.path], into: appState)
        try E2EProbeUtil.expect(ids.count == 2, "expected 2 imported assets, got \(ids.count)")
        let a1 = ids[0]
        _ = lib.checkpoint(truncate: true)

        // 1. Verify default OCap write governance is `propose_only` and mint an attenuated token
        let ocapRes = try E2EProbeUtil.unwrap(lib.workflowGet(section: "ocap_status"), "ocap_status failed")
        let ocapData = FFIJSON.unwrapData(ocapRes)
        let defaultMode = FFIJSON.str(ocapData, "defaultWriteMode", "writeMode") ?? ""
        let libId = FFIJSON.str(ocapData, "libraryId") ?? ""
        try E2EProbeUtil.expect(defaultMode == "propose_only" && !libId.isEmpty, "unexpected ocap_status: mode=\(defaultMode) libId=\(libId)")

        let mintRes = try E2EProbeUtil.unwrap(
            lib.workflowMutate(op: "ocap.mint", payload: [
                "label": "Stage3CuratorBot",
                "writeMode": "propose_only",
                "ttlSeconds": 600,
            ]),
            "ocap.mint failed"
        )
        let mintData = FFIJSON.unwrapData(mintRes)
        let capToken = FFIJSON.str(mintData, "token") ?? ""
        let claims = (mintData["claims"] as? [String: Any]) ?? [:]
        let capJti = (claims["jti"] as? String) ?? ""
        try E2EProbeUtil.expect(capToken.hasPrefix("trove_cap_v1.") && !capJti.isEmpty, "invalid minted OCap token")

        // Snapshot undo_log count before proposal staging
        let catalogPath = libURL.appendingPathComponent("catalog.sqlite").path
        let undoCountBefore = E2EProbeUtil.sqliteScalarInt64(dbPath: catalogPath, sql: "SELECT COUNT(*) FROM undo_log;") ?? -1

        // 2. Invoke in-place `--mcp` with OCap `propose_only` token -> stages proposal in `STATE_DIR/agent-sandbox/`
        let mcpRequests: [[String: Any]] = [
            [
                "jsonrpc": "2.0",
                "id": 1,
                "method": "initialize",
                "params": [
                    "protocolVersion": "2025-06-18",
                    "capabilities": [:],
                    "clientInfo": ["name": "v100-s3-probe", "version": "1.0.0"],
                ],
            ],
            [
                "jsonrpc": "2.0",
                "id": 2,
                "method": "tools/call",
                "params": [
                    "name": "item_update",
                    "arguments": [
                        "id": a1,
                        "star": 5,
                        "tags_add": ["s3-curated", "hero"],
                        "annotation": "Proposed by Stage3CuratorBot",
                        "dry_run": false,
                    ],
                ],
            ],
        ]
        let selfBin = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.path
        let mcpExec = await Task.detached(priority: .userInitiated) {
            E2EProbeUtil.runMCPProcess(
                executablePath: selfBin,
                arguments: [
                    "--mcp", "--lib", libURL.path,
                    "--state-dir", stateDir.path,
                    "--allow-write",
                    "--cap-token", capToken,
                ],
                requests: mcpRequests
            )
        }.value

        let updParsed = E2EProbeUtil.parseMCPToolResult(mcpExec.responses[2])
        let updSC = (mcpExec.responses[2]?["result"] as? [String: Any])?["structuredContent"] as? [String: Any]
        let proposedFlag = (updSC?["proposed"] as? Bool) ?? (updParsed.obj?["proposed"] as? Bool) ?? false
        let writeModeReturned = (updSC?["writeMode"] as? String) ?? (updParsed.obj?["writeMode"] as? String) ?? ""
        let proposalId = (updSC?["proposalId"] as? String) ?? (updParsed.obj?["proposalId"] as? String) ?? ""
        try E2EProbeUtil.expect(
            mcpExec.exitCode == 0 && !updParsed.isError && proposedFlag && writeModeReturned == "propose_only" && !proposalId.isEmpty,
            "MCP propose_only staging failed: exit=\(mcpExec.exitCode) err=\(updParsed.isError) proposed=\(proposedFlag) mode=\(writeModeReturned) pid=\(proposalId) text=\(updParsed.text)"
        )

        // 3. Verify zero library pollution & sandbox lives strictly under `STATE_DIR/agent-sandbox/`
        let libTopEntries = Set((try? fm.contentsOfDirectory(atPath: libURL.path)) ?? [])
        let allowedLibEntries: Set<String> = [
            "manifest.json", "catalog.sqlite", "catalog.sqlite-wal", "catalog.sqlite-shm",
            "media", "attachments", ".stignore",
        ]
        let unexpectedEntries = libTopEntries.subtracting(allowedLibEntries)
        let sandboxDB = stateDir.appendingPathComponent("agent-sandbox/\(libId).sqlite")
        let sandboxOutsideOk = unexpectedEntries.isEmpty
            && !fm.fileExists(atPath: libURL.appendingPathComponent("agent-sandbox").path)
            && fm.fileExists(atPath: sandboxDB.path)

        // Main catalog MUST remain untouched before approval
        let starBeforeApprove = E2EProbeUtil.sqliteScalarInt64(
            dbPath: catalogPath,
            sql: "SELECT COALESCE(star, 0) FROM assets WHERE id = ?1;",
            bindText: a1
        ) ?? -1
        let untouchedBeforeApprove = (starBeforeApprove == 0)

        // 4. Read pending proposal via `workflow_get("agent_proposals:pending")`
        let pendRes = try E2EProbeUtil.unwrap(lib.workflowGet(section: "agent_proposals:pending"), "agent_proposals:pending failed")
        let pendData = FFIJSON.unwrapData(pendRes)
        let pendingCount = FFIJSON.int(pendData, "pendingCount") ?? 0
        let proposals = FFIJSON.dictArray(pendData, "proposals") ?? []
        let hasMatchedProposal = proposals.contains { ($0["id"] as? String) == proposalId }

        // 5. Approve proposal -> synthesizes ONE atomic `undo_log` entry & mutates main library
        let approveRes = try E2EProbeUtil.unwrap(
            lib.workflowMutate(op: "agent_proposal.approve", payload: [
                "proposalId": proposalId,
                "feedback": "Approved in v100_s3 probe",
            ]),
            "agent_proposal.approve failed"
        )
        let approveData = FFIJSON.unwrapData(approveRes)
        let approveStatus = FFIJSON.str(approveData, "status") ?? ""
        let appliedOps = FFIJSON.int(approveData, "appliedOps") ?? 0
        _ = lib.checkpoint(truncate: true)

        let briefAfterApprove = E2EProbeUtil.itemBrief(id: a1, in: appState)
        let undoCountAfterApprove = E2EProbeUtil.sqliteScalarInt64(dbPath: catalogPath, sql: "SELECT COUNT(*) FROM undo_log;") ?? -1
        let approvedOk = FFIJSON.isSuccess(approveRes)
            && approveStatus == "approved"
            && appliedOps >= 1
            && briefAfterApprove?.star == 5
            && (briefAfterApprove?.tags.contains("s3-curated") == true)
            && undoCountAfterApprove == undoCountBefore + 1

        // 6. Single-step ⌘Z undo (`lib.undo`) MUST revert ALL approved mutations cleanly
        let undoRes = lib.undo(journalDir: nil)
        _ = lib.checkpoint(truncate: true)
        let briefAfterUndo = E2EProbeUtil.itemBrief(id: a1, in: appState)
        let undoOk = FFIJSON.isSuccess(undoRes)
            && (briefAfterUndo?.star ?? 0) == 0
            && (briefAfterUndo?.tags.contains("s3-curated") == false)

        // 7. Revoke minted OCap jti
        let revokeRes = lib.workflowMutate(op: "ocap.revoke", payload: ["jti": capJti])
        let revokedOk = FFIJSON.isSuccess(revokeRes)
            && (FFIJSON.unwrapData(revokeRes ?? [:])["revoked"] as? Bool) == true

        let passed = sandboxOutsideOk && untouchedBeforeApprove && pendingCount >= 1
            && hasMatchedProposal && approvedOk && undoOk && revokedOk
        return ProbeCaseOutcome(
            passed: passed,
            detail: passed
                ? "OCap propose_only staged in STATE_DIR/agent-sandbox (0 .trovelib pollution), approved into +1 undo_log entry (star=5, tag=s3-curated), single undo reverted to star=0, jti revoked"
                : "sandboxOut=\(sandboxOutsideOk)(unexp=\(unexpectedEntries)) untouched=\(untouchedBeforeApprove)(\(starBeforeApprove)) pend=\(pendingCount)/\(hasMatchedProposal) approved=\(approvedOk)(status=\(approveStatus),ops=\(appliedOps),star=\(briefAfterApprove?.star ?? -1),undo=\(undoCountBefore)->\(undoCountAfterApprove)) undo=\(undoOk)(star=\(briefAfterUndo?.star ?? -1)) rev=\(revokedOk)",
            metrics: [
                "pending_before_approve": pendingCount,
                "undo_log_delta": Int(undoCountAfterApprove - undoCountBefore),
            ]
        )
    }
}

// MARK: - Case 3: Plan C Thin `trove` CLI 1.0 (`resolve` 3-Layer CAS, `refs`, `mount` clonefile, `completions`, `--privacy-safe`)

@MainActor
private func runV100S3CLI10ResolveRefsMountPrivacy(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "v100_s3", name: "v100_s3_cli_1_0_resolve_refs_mount_privacy") {
        let cliInfo = try E2EProbeUtil.unwrap(
            v100s3ResolveCLIBinaryURL(),
            "missing trove CLI binary (run ./tools/build_native_mac_app.sh --shared-ffi-dylib first)"
        )
        let cliPath = cliInfo.url.path
        let caseDir = try E2EProbeUtil.makeTempDir("v100_s3_cli10", under: tempRoot)
        let libURL = try E2EProbeUtil.makeTempManagedLib(under: caseDir, name: "CLI10Lib")
        let fm = FileManager.default

        let pubImg = caseDir.appendingPathComponent("public_shot.png")
        let secImg = caseDir.appendingPathComponent("vault_secret.png")
        try E2EProbeUtil.expect(
            E2EProbeUtil.writeSyntheticImage(to: pubImg, width: 80, height: 60, r: 45, g: 175, b: 235, type: .png)
                && E2EProbeUtil.writeSyntheticImage(to: secImg, width: 80, height: 60, r: 220, g: 35, b: 65, type: .png),
            "failed generating CLI test PNGs"
        )
        let pubRawBytes = try Data(contentsOf: pubImg)
        let pubShaData = v100s3SHA256Data(pubRawBytes)
        let pubShaHex = v100s3Hex(pubShaData)
        let pubSha16 = String(pubShaHex.prefix(16))

        let (appState, lib) = try await E2EProbeUtil.openManagedAppState(at: libURL, timeout: 5.0)
        defer {
            appState.ingestManager.shutdown()
            appState.libraryWatcher?.stop()
        }

        let vaultFolderId = try E2EProbeUtil.unwrap(
            E2EProbeUtil.createFolder(name: "SecretCLI", in: appState),
            "failed creating SecretCLI folder"
        )
        let importedIds = E2EProbeUtil.importFiles([pubImg.path, secImg.path], into: appState)
        try E2EProbeUtil.expect(importedIds.count == 2, "expected 2 imported items")
        var idByName: [String: String] = [:]
        for i in 0..<lib.itemCount {
            if let b = lib.itemBrief(itemIdx: UInt32(i)) { idByName[b.name] = b.id }
        }
        let pubId = try E2EProbeUtil.unwrap(idByName["public_shot"], "missing public_shot")
        let secId = try E2EProbeUtil.unwrap(idByName["vault_secret"], "missing vault_secret")

        _ = lib.updateItems(ids: [secId], spec: ["addFolders": [vaultFolderId]], journalDir: nil)
        let vaultSetRes = lib.workflowMutate(op: "vault_folders.set", payload: ["folderIds": [vaultFolderId]])
        try E2EProbeUtil.expect(FFIJSON.isSuccess(vaultSetRes), "failed registering SecretCLI as Private Vault")
        appState.refreshSummary()
        appState.setFolderPrivacy(folderId: vaultFolderId, aiIndexingAllowed: false, mcpVisible: false)
        let privacySet = await E2EProbeUtil.waitUntil(timeout: 5.0) {
            !appState.effectiveFolderPrivacy(for: vaultFolderId).mcpVisible
        }
        try E2EProbeUtil.expect(privacySet, "failed applying Private Vault privacy on SecretCLI folder")
        _ = lib.checkpoint(truncate: true)

        let catalogPath = libURL.appendingPathComponent("catalog.sqlite").path
        try E2EProbeUtil.expect(
            v100s3SetAssetSHA256Blob(dbPath: catalogPath, assetId: pubId, sha256: pubShaData),
            "failed persisting content_sha256 blob for CAS self-healing test"
        )
        _ = lib.checkpoint(truncate: true)

        let stateEnv = ["TROVE_STATE_DIR": TrovePaths.stateRoot().path]

        // 1. `--version` + `--privacy-safe search --json` (`schemaVersion: 1`, 0 Vault leak)
        let verRes = await Task.detached(priority: .userInitiated) {
            v100s3RunProcess(executablePath: cliPath, arguments: ["--version"], extraEnv: stateEnv)
        }.value
        let searchRes = await Task.detached(priority: .userInitiated) {
            v100s3RunProcess(
                executablePath: cliPath,
                arguments: ["--privacy-safe", "search", libURL.path, "--json"],
                extraEnv: stateEnv
            )
        }.value
        let sj = searchRes.jsonDict ?? [:]
        let searchItems = (sj["items"] as? [[String: Any]]) ?? []
        let searchIds = searchItems.compactMap { $0["id"] as? String }
        let pubItemJSON = searchItems.first { ($0["id"] as? String) == pubId }
        let searchOk = verRes.exitCode == 0
            && searchRes.exitCode == 0
            && (sj["schemaVersion"] as? NSNumber)?.intValue == 1
            && (sj["ok"] as? Bool) == true
            && searchIds == [pubId]
            && !searchRes.stdout.contains(secId)
            && !searchRes.stdout.contains("vault_secret")
            && ((pubItemJSON?["canonicalUri"] as? String)?.contains("/\(pubId)?sha256=\(pubSha16)") == true)

        // 2. `trove resolve`: broken asset ID self-heals via SHA-256 CAS + Vault returns exit code 4
        let healRes = await Task.detached(priority: .userInitiated) {
            v100s3RunProcess(
                executablePath: cliPath,
                arguments: [
                    "--privacy-safe", "resolve",
                    "trove://a/oldlib/BROKEN_ROTATED_ID?sha256=\(pubSha16)&t=2.5&xywh=0.1,0.2,0.5,0.5",
                    "--lib", libURL.path, "--json",
                ],
                extraEnv: stateEnv
            )
        }.value
        let hj = healRes.jsonDict ?? [:]
        let anchorDict = (hj["anchor"] as? [String: Any]) ?? [:]
        let healOk = healRes.exitCode == 0
            && (hj["schemaVersion"] as? NSNumber)?.intValue == 1
            && (hj["resolvedId"] as? String) == pubId
            && (hj["healed"] as? Bool) == true
            && (hj["resolvedBy"] as? String) == "sha256_cas"
            && (anchorDict["t"] as? String) == "2.5"

        let vaultResolveRes = await Task.detached(priority: .userInitiated) {
            v100s3RunProcess(
                executablePath: cliPath,
                arguments: ["--privacy-safe", "resolve", "trove://a/any/\(secId)", "--lib", libURL.path, "--json"],
                extraEnv: stateEnv
            )
        }.value
        let vaultResolveDenied = vaultResolveRes.exitCode == 4
            && (vaultResolveRes.jsonDict?["schemaVersion"] as? NSNumber)?.intValue == 1

        // 3. `trove refs add/list/remove` + Vault denied (exit 4)
        let refAddRes = await Task.detached(priority: .userInitiated) {
            v100s3RunProcess(
                executablePath: cliPath,
                arguments: [
                    "--privacy-safe", "refs", "add", pubId,
                    "--uri", "obsidian://open?vault=Studio&file=Stage3Spec",
                    "--kind", "obsidian",
                    "--title", "Stage 3 Spec",
                    "--id", "ref_s3_cli_1",
                    "--lib", libURL.path, "--json",
                ],
                extraEnv: stateEnv
            )
        }.value
        let refListRes = await Task.detached(priority: .userInitiated) {
            v100s3RunProcess(
                executablePath: cliPath,
                arguments: ["--privacy-safe", "refs", "list", pubId, "--lib", libURL.path, "--json"],
                extraEnv: stateEnv
            )
        }.value
        let refVaultRes = await Task.detached(priority: .userInitiated) {
            v100s3RunProcess(
                executablePath: cliPath,
                arguments: [
                    "--privacy-safe", "refs", "add", secId,
                    "--uri", "figma://file/blocked",
                    "--lib", libURL.path, "--json",
                ],
                extraEnv: stateEnv
            )
        }.value
        let refRmRes = await Task.detached(priority: .userInitiated) {
            v100s3RunProcess(
                executablePath: cliPath,
                arguments: ["--privacy-safe", "refs", "remove", "ref_s3_cli_1", "--lib", libURL.path, "--json"],
                extraEnv: stateEnv
            )
        }.value
        let rlj = refListRes.jsonDict ?? [:]
        let refsOk = refAddRes.exitCode == 0
            && refListRes.exitCode == 0
            && (rlj["count"] as? NSNumber)?.intValue == 1
            && refVaultRes.exitCode == 4
            && refRmRes.exitCode == 0
            && (refRmRes.jsonDict?["removed"] as? Bool) == true

        // 4. `trove mount`: APFS clonefile projection via `--ids -`, manifest present, inside-lib exit 3, Vault exit 4
        let mountDir = caseDir.appendingPathComponent("mounted_projection", isDirectory: true)
        let mountRes = await Task.detached(priority: .userInitiated) {
            v100s3RunProcess(
                executablePath: cliPath,
                arguments: [
                    "--privacy-safe", "mount",
                    "--lib", libURL.path,
                    "--ids", "-",
                    "--verify-sha256",
                    mountDir.path,
                    "--json",
                ],
                stdinText: "\(pubId)\n",
                extraEnv: stateEnv
            )
        }.value
        let mj = mountRes.jsonDict ?? [:]
        let manifestExists = fm.fileExists(atPath: mountDir.appendingPathComponent(".trove-mount-manifest.json").path)
        let projectedFiles = ((try? fm.contentsOfDirectory(atPath: mountDir.path)) ?? []).filter { $0.hasSuffix(".png") }

        let mountInsideRes = await Task.detached(priority: .userInitiated) {
            v100s3RunProcess(
                executablePath: cliPath,
                arguments: ["--privacy-safe", "mount", "all", libURL.appendingPathComponent("bad_inside").path, "--lib", libURL.path, "--json"],
                extraEnv: stateEnv
            )
        }.value
        let mountVaultRes = await Task.detached(priority: .userInitiated) {
            v100s3RunProcess(
                executablePath: cliPath,
                arguments: ["--privacy-safe", "mount", vaultFolderId, caseDir.appendingPathComponent("bad_vault_mnt").path, "--lib", libURL.path, "--json"],
                extraEnv: stateEnv
            )
        }.value
        let mountOk = mountRes.exitCode == 0
            && (mj["schemaVersion"] as? NSNumber)?.intValue == 1
            && (mj["mountedCount"] as? NSNumber)?.intValue == 1
            && manifestExists
            && projectedFiles.count == 1
            && mountInsideRes.exitCode == 3
            && mountVaultRes.exitCode == 4

        // 5. `trove completions zsh|bash|fish`
        var compOk = true
        for sh in ["zsh", "bash", "fish"] {
            let r = await Task.detached(priority: .userInitiated) {
                v100s3RunProcess(executablePath: cliPath, arguments: ["completions", sh], extraEnv: stateEnv)
            }.value
            if r.exitCode != 0
                || !r.stdout.contains("resolve")
                || !r.stdout.contains("refs")
                || !r.stdout.contains("mount")
                || !r.stdout.contains("events")
            {
                compOk = false
                break
            }
        }

        let passed = searchOk && healOk && vaultResolveDenied && refsOk && mountOk && compOk
        return ProbeCaseOutcome(
            passed: passed,
            detail: passed
                ? "CLI (\(cliInfo.isThinLauncher ? "Plan C thin" : "cargo")) schemaVersion=1, --privacy-safe 0 leak, CAS resolve self-heal, refs CRUD+exit4, APFS mount+manifest+exit3/4, completions(zsh/bash/fish) ok"
                : "search=\(searchOk)(code=\(searchRes.exitCode),ids=\(searchIds)) heal=\(healOk)(code=\(healRes.exitCode),\(healRes.stdout)) vaultRes=\(vaultResolveDenied)(\(vaultResolveRes.exitCode)) refs=\(refsOk)(add=\(refAddRes.exitCode),ls=\(refListRes.exitCode),v=\(refVaultRes.exitCode),rm=\(refRmRes.exitCode)) mount=\(mountOk)(code=\(mountRes.exitCode),man=\(manifestExists),files=\(projectedFiles.count),in=\(mountInsideRes.exitCode),v=\(mountVaultRes.exitCode)) comp=\(compOk)",
            metrics: [
                "thin_launcher": cliInfo.isThinLauncher ? 1 : 0,
                "mounted_files": projectedFiles.count,
            ]
        )
    }
}

// MARK: - Case 4: Adobe XMP 3.0 Roundtrip + In-Place Read-Only Guard + W3C DTCG `.tokens.json` (0 Vault Leak)

@MainActor
private func runV100S3XMPv3AndDTCGTokensExport(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "v100_s3", name: "v100_s3_xmp_v3_and_dtcg_tokens_export") {
        let caseDir = try E2EProbeUtil.makeTempDir("v100_s3_xmp_dtcg", under: tempRoot)
        let fm = FileManager.default

        // --- Part A: Adobe XMP 3.0 Roundtrip & In-Place Read-Only Guard ---
        let inPlaceDir = try E2EProbeUtil.makeTempDir("InPlaceXMPv3", under: caseDir)
        let heroImg = inPlaceDir.appendingPathComponent("studio_hero.png")
        try E2EProbeUtil.expect(
            E2EProbeUtil.writeSyntheticImage(to: heroImg, width: 80, height: 60, r: 230, g: 135, b: 65, type: .png),
            "failed writing In-Place hero PNG"
        )
        let xmpSidecarURL = inPlaceDir.appendingPathComponent("studio_hero.xmp")
        let initialXMPv3 = """
        <?xpacket begin="" id="W5M0MpCehiHzreSzNTczkc9d"?>
        <x:xmpmeta xmlns:x="adobe:ns:meta/">
          <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
            <rdf:Description rdf:about=""
                xmlns:xmp="http://ns.adobe.com/xap/1.0/"
                xmlns:dc="http://purl.org/dc/elements/1.1/"
                xmlns:xmpMM="http://ns.adobe.com/xap/1.0/mm/"
                xmlns:xmpDM="http://ns.adobe.com/xmp/1.0/DynamicMedia/"
                xmlns:mwg-rs="http://www.metadataworkinggroup.com/schemas/regions/"
                xmlns:stArea="http://ns.adobe.com/xmp/sType/Area#"
                xmlns:stDim="http://ns.adobe.com/xap/1.0/sType/Dimensions#"
                xmlns:iptcExt="http://iptc.org/std/Iptc4xmpExt/2008-02-29/"
                xmp:Rating="4"
                xmpMM:DocumentID="uuid:doc-s3-001"
                xmpMM:OriginalDocumentID="uuid:orig-s3-001"
                iptcExt:DigitalSourceType="http://cv.iptc.org/newscodes/digitalsourcetype/digitalCapture">
              <dc:subject>
                <rdf:Bag>
                  <rdf:li>editorial</rdf:li>
                  <rdf:li>xmp3-grade</rdf:li>
                </rdf:Bag>
              </dc:subject>
              <dc:description>
                <rdf:Alt>
                  <rdf:li xml:lang="x-default">XMP 3.0 Hero Frame</rdf:li>
                </rdf:Alt>
              </dc:description>
              <dc:rights>
                <rdf:Alt>
                  <rdf:li xml:lang="x-default">Copyright 2026 Trove Studio</rdf:li>
                </rdf:Alt>
              </dc:rights>
              <xmpDM:Tracks>
                <rdf:Bag>
                  <rdf:li rdf:parseType="Resource">
                    <xmpDM:trackName>Markers</xmpDM:trackName>
                    <xmpDM:frameRate>f24</xmpDM:frameRate>
                    <xmpDM:markers>
                      <rdf:Seq>
                        <rdf:li rdf:parseType="Resource">
                          <xmpDM:startTime>48</xmpDM:startTime>
                          <xmpDM:name>Key Beat S3</xmpDM:name>
                        </rdf:li>
                      </rdf:Seq>
                    </xmpDM:markers>
                  </rdf:li>
                </rdf:Bag>
              </xmpDM:Tracks>
              <mwg-rs:Regions rdf:parseType="Resource">
                <mwg-rs:AppliedToDimensions stDim:w="80" stDim:h="60" stDim:unit="pixel"/>
                <mwg-rs:RegionList>
                  <rdf:Bag>
                    <rdf:li rdf:parseType="Resource">
                      <mwg-rs:Name>Portrait Subject S3</mwg-rs:Name>
                      <mwg-rs:Type>Face</mwg-rs:Type>
                      <mwg-rs:Area stArea:x="0.5" stArea:y="0.4" stArea:w="0.3" stArea:h="0.3" stArea:unit="normalized"/>
                    </rdf:li>
                  </rdf:Bag>
                </mwg-rs:RegionList>
              </mwg-rs:Regions>
            </rdf:Description>
          </rdf:RDF>
        </x:xmpmeta>
        <?xpacket end="w"?>
        """
        try initialXMPv3.write(to: xmpSidecarURL, atomically: true, encoding: .utf8)

        let ipState = AppState()
        ipState.isLiveUITestMode = true
        defer {
            ipState.ingestManager.shutdown()
            ipState.libraryWatcher?.stop()
        }

        let mountRes = await ipState.mountInPlaceFolder(path: inPlaceDir.path, name: "InPlaceXMPv3")
        guard case .success = mountRes, let ipLib = ipState.libHandle, ipState.aliveCount == 1 else {
            throw ProbeFailure("failed mounting InPlaceXMPv3 (alive=\(ipState.aliveCount))")
        }
        let heroId = try E2EProbeUtil.unwrap(ipLib.itemBrief(itemIdx: 0)?.id, "missing studio_hero ID")

        // Guard 1: In-Place `xmp_mode == "off"` MUST refuse `xmp.sync(direction="export")`
        let expOffRes = ipLib.runAction(name: "xmp.sync", params: ["direction": "export"], dryRun: false, journalDir: nil)
        let guardOffOk = (ipState.xmpMode == .off) && !FFIJSON.isSuccess(expOffRes)

        // Guard 2: Switch to `xmp_mode == "read"` -> import succeeds, `export` MUST still be refused!
        ipState.setXmpMode(.read)
        let switchedReadOk = await E2EProbeUtil.waitUntil(timeout: 5.0) { ipState.xmpMode == .read }
        let impReadRes = ipLib.runAction(name: "xmp.sync", params: ["direction": "import"], dryRun: false, journalDir: nil)
        let expReadRes = ipLib.runAction(name: "xmp.sync", params: ["direction": "export"], dryRun: false, journalDir: nil)
        let briefAfterReadImport = E2EProbeUtil.itemBrief(id: heroId, in: ipState)
        let guardReadOk = switchedReadOk
            && FFIJSON.isSuccess(impReadRes)
            && !FFIJSON.isSuccess(expReadRes)
            && briefAfterReadImport?.star == 4
            && (briefAfterReadImport?.tags.contains("xmp3-grade") == true)

        // Roundtrip: Switch to `xmp_mode == "readwrite"` -> update star 4 -> 5 + tag -> XMP 3.0 namespaces preserved losslessly!
        ipState.setXmpMode(.readwrite)
        let switchedRWOk = await E2EProbeUtil.waitUntil(timeout: 5.0) { ipState.xmpMode == .readwrite }
        let updRes = ipLib.updateItems(
            ids: [heroId],
            spec: ["star": 5, "addTags": ["approved-s3"]],
            journalDir: nil
        )
        let xmpAfterText = (try? String(contentsOf: xmpSidecarURL, encoding: .utf8)) ?? ""
        let xmpV3Preserved = switchedRWOk
            && FFIJSON.isSuccess(updRes)
            && (xmpAfterText.contains("xmp:Rating=\"5\"") || xmpAfterText.contains("<xmp:Rating>5</xmp:Rating>"))
            && xmpAfterText.contains("approved-s3")
            && xmpAfterText.contains("uuid:doc-s3-001")
            && xmpAfterText.contains("Key Beat S3")
            && xmpAfterText.contains("Portrait Subject S3")
            && xmpAfterText.contains("digitalCapture")
            && xmpAfterText.contains("Copyright 2026 Trove Studio")

        // --- Part B: W3C DTCG `.tokens.json` Export (0 Vault Leak + Path Boundary Guard) ---
        let dtcgLibURL = try E2EProbeUtil.makeTempManagedLib(under: caseDir, name: "DTCGLib")
        let (dtcgState, dtcgLib) = try await E2EProbeUtil.openManagedAppState(at: dtcgLibURL, timeout: 5.0)
        defer {
            dtcgState.ingestManager.shutdown()
            dtcgState.libraryWatcher?.stop()
        }

        // Managed `.trovelib` MUST refuse `xmp.sync(direction="export")` (zero-pollution guard)
        let managedXmpRefused = !FFIJSON.isSuccess(
            dtcgLib.runAction(name: "xmp.sync", params: ["direction": "export"], dryRun: false, journalDir: nil)
        )

        let vaultFid = try E2EProbeUtil.unwrap(
            E2EProbeUtil.createFolder(name: "VaultDTCG", in: dtcgState),
            "failed creating VaultDTCG folder"
        )
        let pubPalId = E2EProbeUtil.extractId(from: dtcgLib.createVirtualAsset(
            kind: .palette,
            name: "Studio Brand Palette",
            bodyText: "#FF5500 #1A2B3C #00C2A8",
            bodyJson: ["colors": ["#FF5500", "#1A2B3C", "#00C2A8"]],
            journalDir: nil
        ))
        let secPalId = E2EProbeUtil.extractId(from: dtcgLib.createVirtualAsset(
            kind: .palette,
            name: "VaultSecretPalette",
            bodyText: "#133742 #ABCDEF",
            bodyJson: ["colors": ["#133742", "#ABCDEF"]],
            journalDir: nil
        ))
        try E2EProbeUtil.expect(!pubPalId.isEmpty && !secPalId.isEmpty, "failed creating DTCG virtual palettes")
        _ = dtcgLib.updateItems(ids: [secPalId], spec: ["addFolders": [vaultFid]], journalDir: nil)
        let dtcgVaultRes = dtcgLib.workflowMutate(op: "vault_folders.set", payload: ["folderIds": [vaultFid]])
        try E2EProbeUtil.expect(FFIJSON.isSuccess(dtcgVaultRes), "failed registering VaultDTCG as Private Vault")
        dtcgState.refreshSummary()
        dtcgState.setFolderPrivacy(folderId: vaultFid, aiIndexingAllowed: false, mcpVisible: false)
        let dtcgPrivSet = await E2EProbeUtil.waitUntil(timeout: 5.0) {
            !dtcgState.effectiveFolderPrivacy(for: vaultFid).mcpVisible
        }
        try E2EProbeUtil.expect(dtcgPrivSet, "failed applying Vault privacy on VaultDTCG")
        _ = dtcgLib.checkpoint(truncate: true)

        let dtcgOutDir = try E2EProbeUtil.makeTempDir("dtcg_out", under: caseDir)
        let cliInfo = try E2EProbeUtil.unwrap(v100s3ResolveCLIBinaryURL(), "missing trove CLI binary for DTCG export")
        let dtcgCLI = await Task.detached(priority: .userInitiated) {
            v100s3RunProcess(
                executablePath: cliInfo.url.path,
                arguments: [
                    "--privacy-safe", "export", dtcgLibURL.path,
                    "--all",
                    "--format", "dtcg",
                    "--out", dtcgOutDir.path,
                    "--json",
                ],
                extraEnv: ["TROVE_STATE_DIR": TrovePaths.stateRoot().path]
            )
        }.value

        let tokenFiles = ((try? fm.contentsOfDirectory(atPath: dtcgOutDir.path)) ?? []).filter { $0.hasSuffix(".tokens.json") }
        let tokenText: String = {
            guard let first = tokenFiles.first else { return "" }
            return (try? String(contentsOf: dtcgOutDir.appendingPathComponent(first), encoding: .utf8)) ?? ""
        }()
        let tokenJSON = tokenText.data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
        let lowerTokenText = tokenText.lowercased()
        let dtcgOk = dtcgCLI.exitCode == 0
            && !tokenFiles.isEmpty
            && tokenJSON != nil
            && tokenText.contains("\"$type\"")
            && tokenText.contains("\"$value\"")
            && lowerTokenText.contains("ff5500")
            && !tokenText.contains("VaultSecretPalette")
            && !lowerTokenText.contains("133742")

        // Path boundary guard: exporting DTCG inside `.trovelib` MUST be refused
        let insideOut = dtcgLibURL.appendingPathComponent("evil_export")
        let insideCLI = await Task.detached(priority: .userInitiated) {
            v100s3RunProcess(
                executablePath: cliInfo.url.path,
                arguments: [
                    "--privacy-safe", "export", dtcgLibURL.path,
                    "--all",
                    "--format", "dtcg",
                    "--out", insideOut.path,
                    "--json",
                ],
                extraEnv: ["TROVE_STATE_DIR": TrovePaths.stateRoot().path]
            )
        }.value
        let dtcgBoundaryOk = insideCLI.exitCode != 0 && !fm.fileExists(atPath: insideOut.path)

        let passed = guardOffOk && guardReadOk && xmpV3Preserved && managedXmpRefused && dtcgOk && dtcgBoundaryOk
        return ProbeCaseOutcome(
            passed: passed,
            detail: passed
                ? "XMP 3.0 In-Place off/read guards + readwrite lossless roundtrip (xmpMM/xmpDM/mwg-rs/iptcExt/dc:rights) & W3C DTCG .tokens.json export (0 Vault leak, boundary guard) ok"
                : "offGuard=\(guardOffOk) readGuard=\(guardReadOk)(star=\(briefAfterReadImport?.star ?? -1)) xmpV3=\(xmpV3Preserved) managedRef=\(managedXmpRefused) dtcg=\(dtcgOk)(code=\(dtcgCLI.exitCode),files=\(tokenFiles.count),out=\(dtcgCLI.stdout.prefix(200))) bound=\(dtcgBoundaryOk)(\(insideCLI.exitCode))",
            metrics: ["dtcg_files": tokenFiles.count]
        )
    }
}

// MARK: - Case 5: 24-Item Multimodal `DemoLibraryGenerator` (<3s) + 3-Layer Canonical URI + `x-callback-url` Allowlist

@MainActor
private func runV100S3DemoLibrary24ItemsAndCanonicalURI(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "v100_s3", name: "v100_s3_demo_library_24_items_and_canonical_uri") {
        let caseDir = try E2EProbeUtil.makeTempDir("v100_s3_demo_uri", under: tempRoot)
        let demoURL = caseDir.appendingPathComponent("Trove Studio Demo.trovelib", isDirectory: true)
        let cacheDir = TrovePaths.indexCacheDir().path

        // 1. Synthesize 24-item multimodal `.trovelib` in code and verify < 3.0s
        let genRes = try await Task.detached(priority: .userInitiated) {
            try await DemoLibraryGenerator.ensureDemoLibrary(
                at: demoURL,
                cacheDir: cacheDir,
                isEnglish: false,
                forceRegenerate: true
            )
        }.value

        let timingOk = genRes.itemCount == 24 && genRes.elapsedSeconds < 3.0 && !genRes.reusedExisting
        let catalogPath = demoURL.appendingPathComponent("catalog.sqlite").path
        let moodboardEdgeCount = E2EProbeUtil.sqliteScalarInt64(
            dbPath: catalogPath,
            sql: "SELECT COUNT(*) FROM moodboard_edges;"
        ) ?? 0
        let trailStepCount = E2EProbeUtil.sqliteScalarInt64(
            dbPath: catalogPath,
            sql: "SELECT COUNT(*) FROM trail_steps;"
        ) ?? 0

        // Open in primary WorkspaceWindowManager session so TroveURLSchemeRouter resolves Layers 1..3 live!
        let primary = WorkspaceWindowManager.shared.primaryAppState
        let prevLibPath = primary.libraryPath
        primary.isLiveUITestMode = true
        defer {
            primary.shutdownSession(synchronousCheckpoint: true, keepIngestAlive: false)
            if !prevLibPath.isEmpty {
                primary.openLibrary(path: prevLibPath)
            }
        }

        primary.openLibrary(path: demoURL.path)
        let openedOk = await E2EProbeUtil.waitUntil(timeout: 5.0) {
            primary.libHandle != nil && primary.aliveCount == 24
        }
        let lib = try E2EProbeUtil.unwrap(primary.libHandle, "failed opening generated demo library")

        // Verify multimodal coverage: images + video (mp4) + audio (m4a) + 3D (glb) + virtual assets
        var exts = Set<String>()
        var firstAssetId = ""
        for i in 0..<lib.itemCount {
            if let b = lib.itemBrief(itemIdx: UInt32(i)) {
                exts.insert(b.ext.lowercased())
                if firstAssetId.isEmpty && (b.ext.lowercased() == "png" || b.ext.lowercased() == "jpg") {
                    firstAssetId = b.id
                }
            }
        }
        let multimodalOk = openedOk
            && (exts.contains("mov") || exts.contains("mp4"))
            && exts.contains("m4a")
            && exts.contains("glb")
            && moodboardEdgeCount >= 1
            && trailStepCount >= 3
            && !firstAssetId.isEmpty

        // 2. Seed deterministic SHA-256 on firstAssetId & verify Canonical URI build + parse + 3-layer CAS self-healing
        try v100s3CheckCanonicalURIs()
        let libId = TroveAutomationPrivacyGuard.resolvedLibraryId(for: primary)
        let synthSha = v100s3SHA256Data(Data("demo-canonical-cas-\(firstAssetId)".utf8))
        let synthSha16 = String(v100s3Hex(synthSha).prefix(16))
        try E2EProbeUtil.expect(
            v100s3SetAssetSHA256Blob(dbPath: catalogPath, assetId: firstAssetId, sha256: synthSha),
            "failed setting demo asset SHA-256"
        )
        _ = lib.checkpoint(truncate: true)

        let builtStr = TroveCanonicalURI.buildString(
            libraryId: libId,
            assetId: firstAssetId,
            sha256Hex: synthSha16,
            revision: 2,
            timeRange: TroveTimeRangeAnchor(startSeconds: 1.5, endSeconds: 4.0),
            region: TroveSpatialRegionAnchor(x: 10, y: 20, w: 30, h: 40, isPercent: true),
            page: 3
        )
        let parsedURI = URL(string: builtStr).flatMap(TroveCanonicalURI.parse)
        let uriRoundtripOk = parsedURI?.libraryId == libId
            && parsedURI?.assetId == firstAssetId
            && parsedURI?.sha256Prefix == synthSha16
            && parsedURI?.revision == 2
            && parsedURI?.page == 3
            && parsedURI?.timeRange?.startSeconds == 1.5
            && parsedURI?.region?.isPercent == true

        // Layer 1 direct resolve via silent `x-callback-url/resolve`
        let directURL = try E2EProbeUtil.unwrap(
            URL(string: "trove://x-callback-url/resolve?uri=\(builtStr.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "")"),
            "invalid direct x-callback resolve URL"
        )
        let directOutcome = await TroveURLSchemeRouter.routeWithOutcome(directURL)
        let layer1Ok = directOutcome.succeeded
            && directOutcome.payload["assetId"] == firstAssetId
            && directOutcome.payload["healed"] == "0"

        // Layer 3 CAS SHA-256 self-healing when assetId is stale/rotated
        let staleURI = "trove://a/\(libId)/STALE_MIGRATED_ID_999?sha256=\(synthSha16)"
        let healURL = try E2EProbeUtil.unwrap(
            URL(string: "trove://x-callback-url/resolve?uri=\(staleURI.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "")"),
            "invalid CAS heal x-callback URL"
        )
        let healOutcome = await TroveURLSchemeRouter.routeWithOutcome(healURL)
        let layer3CASOk = healOutcome.succeeded
            && healOutcome.payload["assetId"] == firstAssetId
            && healOutcome.payload["healed"] == "1"

        // 3. `x-callback-url` strict scheme allowlist: native apps allowed, non-allowlisted / phishing / injection rejected
        let allowedSamples = [
            "obsidian://open?vault=Studio",
            "raycast://extensions/trove/search",
            "shortcuts://run-shortcut?name=Trove",
            "figma://file/abc123",
        ]
        let blockedSamples = [
            "javascript:alert(1)",
            "https://evil.example.com/steal",
            "http://127.0.0.1:8080/leak",
            "file:///etc/passwd",
            "data:text/html,<script>alert(1)</script>",
            "evilcustom://exfiltrate",
            "obsidian://open?vault=x\r\ninjected",
        ]
        let allowlistAcceptOk = allowedSamples.allSatisfy { TroveXCallbackPolicy.validatedCallbackURL(from: $0) != nil }
        let allowlistRejectOk = blockedSamples.allSatisfy { TroveXCallbackPolicy.validatedCallbackURL(from: $0) == nil }

        let passed = timingOk && multimodalOk && uriRoundtripOk && layer1Ok && layer3CASOk
            && allowlistAcceptOk && allowlistRejectOk
        return ProbeCaseOutcome(
            passed: passed,
            detail: passed
                ? String(format: "DemoLibrary 24 items synthesized in %.2fs (%.1f KiB, edges=%lld, trailSteps=%lld), Canonical URI L1+L3 CAS self-heal ok, x-callback-url allowlist rejected 7/7 blocked schemes", genRes.elapsedSeconds, Double(genRes.totalBytes) / 1024.0, moodboardEdgeCount, trailStepCount)
                : "timing=\(timingOk)(cnt=\(genRes.itemCount),sec=\(genRes.elapsedSeconds)) multi=\(multimodalOk)(open=\(openedOk),exts=\(exts.sorted()),edges=\(moodboardEdgeCount),steps=\(trailStepCount)) uri=\(uriRoundtripOk) l1=\(layer1Ok)(\(directOutcome.payload)) l3=\(layer3CASOk)(\(healOutcome.payload)) allow=\(allowlistAcceptOk)/\(allowlistRejectOk)",
            metrics: [
                "demo_item_count": genRes.itemCount,
                "demo_elapsed_ms": Int((genRes.elapsedSeconds * 1000.0).rounded()),
                "demo_bytes": Int(genRes.totalBytes),
                "moodboard_edges": Int(moodboardEdgeCount),
                "trail_steps": Int(trailStepCount),
            ]
        )
    }
}

// MARK: - Case 6: AppleScript dictionary and haptic feedback

@MainActor
private func runV100S3ScriptingAndHaptics(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "v100_s3", name: "v100_s3_scripting_and_haptics") {
        let root = v100s3RepoRootURL()
        let fm = FileManager.default

        let sdefURL = root.appendingPathComponent("native/TroveMac/Resources/Trove.sdef")
        let doc = try XMLDocument(contentsOf: sdefURL, options: [])
        let suite = try E2EProbeUtil.unwrap(
            doc.rootElement()?.elements(forName: "suite").first { $0.attribute(forName: "code")?.stringValue == "TrvS" },
            "Missing Trove scripting suite"
        )
        let commands = Set(suite.elements(forName: "command").compactMap { $0.attribute(forName: "name")?.stringValue })
        let asset = suite.elements(forName: "class").first { $0.attribute(forName: "name")?.stringValue == "asset" }
        let sdefOk = commands.isSuperset(of: ["search assets", "query assets json"])
            && asset?.elements(forName: "property").contains { $0.attribute(forName: "name")?.stringValue == "canonical uri" } == true

        var bundledSdefOk = true
        if let appBundle = E2EProbeUtil.appBundle(in: root) {
            let bundledSdef = appBundle.appendingPathComponent("Contents/Resources/Trove.sdef")
            let infoPlist = appBundle.appendingPathComponent("Contents/Info.plist")
            let plistDict = (try? PropertyListSerialization.propertyList(
                from: Data(contentsOf: infoPlist),
                options: [],
                format: nil
            )) as? [String: Any]
            bundledSdefOk = fm.contentsEqual(atPath: bundledSdef.path, andPath: sdefURL.path)
                && (plistDict?["NSAppleScriptEnabled"] as? Bool) == true
                && (plistDict?["OSAScriptingDefinition"] as? String) == "Trove.sdef"
        }

        // Verify behavior against the active accessibility preference.
        let prevHapticsEnabled = TroveHaptics.isEnabled
        defer { TroveHaptics.isEnabled = prevHapticsEnabled }

        TroveHaptics.isEnabled = false
        let disabledSilentOk = !TroveHaptics.shouldEmit
        TroveHaptics.isEnabled = true
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let motionPreferenceRespected = (TroveHaptics.shouldEmit == !reduceMotion)
        let hapticsOk = disabledSilentOk && motionPreferenceRespected
            && TroveHapticEvent.zoomDetent.feedbackPattern == .levelChange
            && TroveHapticEvent.snapAlignment.feedbackPattern == .alignment

        return ProbeCaseOutcome(
            passed: sdefOk && bundledSdefOk && hapticsOk,
            detail: "AppleScript commands=\(sdefOk), bundle=\(bundledSdefOk), haptics=\(hapticsOk)",
            metrics: [:]
        )
    }
}
#endif
