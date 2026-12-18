#if TROVE_VERIFY
import AppKit
import CoreGraphics
import CoreText
import CryptoKit
import CTroveFFI
import Foundation
import ImageIO
import Metal
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Suite: p1 (Batch C: In-Place MCP + Semantic Bridge, Multimodal AI & BG Queue, HTTP Range Resume + SHA-256, P3/HDR, Multi-Window & Floating Moodboard)

@MainActor
func runP1CapabilitiesProbeSuite(tempRoot: URL) async -> [E2ECaseResult] {
    [
        await runP1MCPInPlacePrivacyAndSemanticBridge(tempRoot: tempRoot),
        await runP1MultimodalPDFVideoAndBackgroundAIQueue(tempRoot: tempRoot),
        await runP1HTTPRangeResumeAndSHA256Verify(tempRoot: tempRoot),
        await runP1DisplayP3UnificationL0V2AndHDRToggle(tempRoot: tempRoot),
        await runP1MultiWindowSessionsAndFloatingMoodboard(tempRoot: tempRoot),
        await runP1BackgroundOutOfSightResilience(tempRoot: tempRoot),
    ]
}

// MARK: - Case 1: In-Place --mcp End-to-End + 0-Byte Privacy Isolation + Loopback Semantic Bridge + Safe Config Merge

@MainActor
private func runP1MCPInPlacePrivacyAndSemanticBridge(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "p1", name: "p1_mcp_inplace_stdio_privacy_and_semantic_bridge") {
        let caseDir = try E2EProbeUtil.makeTempDir("p1_mcp_probe", under: tempRoot)
        let libURL = caseDir.appendingPathComponent("MCPVault.trovelib", isDirectory: true)
        let seedsDir = try E2EProbeUtil.makeTempDir("Seeds", under: caseDir)
        let mcpStateDir = try E2EProbeUtil.makeTempDir("mcp_state", under: caseDir)

        let publicRedURL = seedsDir.appendingPathComponent("public_red.png")
        let publicBlueURL = seedsDir.appendingPathComponent("public_blue.png")
        let secretRedURL = seedsDir.appendingPathComponent("secret_red.png")
        let secretAuxURL = seedsDir.appendingPathComponent("secret_aux.png")

        try E2EProbeUtil.expect(
            E2EProbeUtil.writeSyntheticImage(to: publicRedURL, width: 64, height: 64, r: 230, g: 45, b: 38, type: .png)
                && E2EProbeUtil.writeSyntheticImage(to: publicBlueURL, width: 64, height: 64, r: 34, g: 92, b: 224, type: .png)
                && E2EProbeUtil.writeSyntheticImage(to: secretRedURL, width: 64, height: 64, r: 232, g: 42, b: 36, type: .png)
                && E2EProbeUtil.writeSyntheticImage(to: secretAuxURL, width: 64, height: 64, r: 220, g: 60, b: 45, type: .png),
            "failed generating synthetic PNG fixtures"
        )

        let (appState, lib) = try await E2EProbeUtil.openManagedAppState(at: libURL, name: "MCPVault", timeout: 5.0)
        defer {
            appState.ingestManager.setSemanticBridgeOverrideForTest(nil)
            appState.shutdownSession(synchronousCheckpoint: true)
        }

        let publicFolderId = E2EProbeUtil.extractId(from: lib.runAction(
            name: "folder.create", params: ["name": "PublicStudio"], dryRun: false, journalDir: appState.journalDir
        ))
        let secretParentId = E2EProbeUtil.extractId(from: lib.runAction(
            name: "folder.create", params: ["name": "SecretVault"], dryRun: false, journalDir: appState.journalDir
        ))
        let secretNestedId = E2EProbeUtil.extractId(from: lib.runAction(
            name: "folder.create",
            params: ["name": "SecretNested", "parent_id": secretParentId],
            dryRun: false,
            journalDir: appState.journalDir
        ))

        let impRes = lib.runAction(
            name: "import.files",
            params: ["paths": [publicRedURL.path, publicBlueURL.path, secretRedURL.path, secretAuxURL.path]],
            dryRun: false,
            journalDir: appState.journalDir
        )
        try E2EProbeUtil.expect(
            (impRes?["status"] as? String) == "success"
                && !publicFolderId.isEmpty && !secretParentId.isEmpty && !secretNestedId.isEmpty
                && lib.itemCount == 4,
            "failed seeding folders/items: count=\(lib.itemCount)"
        )

        var idByName: [String: String] = [:]
        for i in 0..<lib.itemCount {
            if let b = lib.itemBrief(itemIdx: UInt32(i)) { idByName[b.name] = b.id }
        }
        let publicRedId = try E2EProbeUtil.unwrap(idByName["public_red"], "missing expected item IDs: \(idByName)")
        let publicBlueId = try E2EProbeUtil.unwrap(idByName["public_blue"], "missing expected item IDs: \(idByName)")
        let secretRedId = try E2EProbeUtil.unwrap(idByName["secret_red"], "missing expected item IDs: \(idByName)")
        let secretAuxId = try E2EProbeUtil.unwrap(idByName["secret_aux"], "missing expected item IDs: \(idByName)")

        _ = lib.updateItems(ids: [publicRedId, publicBlueId], spec: ["addFolders": [publicFolderId]], journalDir: appState.journalDir)
        _ = lib.updateItems(ids: [secretRedId], spec: ["addFolders": [secretNestedId]], journalDir: appState.journalDir)
        _ = lib.updateItems(ids: [secretAuxId], spec: ["addFolders": [secretParentId]], journalDir: appState.journalDir)
        appState.refreshSummary()

        // Apply privacy ONLY on parent `SecretVault` so downward inheritance covers `SecretNested` too.
        appState.setFolderPrivacy(folderId: secretParentId, aiIndexingAllowed: false, mcpVisible: false)
        let privacyApplied = await E2EProbeUtil.waitUntil(timeout: 5.0) {
            let eff = appState.effectiveFolderPrivacy(for: secretNestedId)
            return !eff.aiIndexingAllowed && !eff.mcpVisible
        }

        // Verify Swift-side PrivacyFirewallStats calculation
        let fwStats = await appState.computePrivacyFirewallStats()
        let fwStatsOk = privacyApplied && fwStats.mcpHiddenFolderCount == 2 && fwStats.mcpHiddenAssetCount == 2 && fwStats.totalAliveAssets == 4

        // Seed OCR + Triage + Stacks (including both a mixed stack and a pure-secret stack)
        appState.extendedMeta.mergeOCRResults([
            publicRedId: "VISIBLE_OCR_NEEDLE_2026 neon exhibition poster",
            secretRedId: "SECRET_OCR_FORBIDDEN_9999 confidential blueprint",
        ])
        appState.setTriage(.pick, forItemIds: [publicRedId, secretRedId])
        _ = appState.extendedMeta.createStack(name: "PublicStack", memberIds: [publicRedId, publicBlueId], leadItemId: publicRedId)
        _ = appState.extendedMeta.createStack(name: "SecretOnlyStack", memberIds: [secretRedId, secretAuxId], leadItemId: secretRedId)
        _ = lib.checkpoint(truncate: true)

        // Seed SQLite `people` + `asset_people` directly so `list_people` is exercised end-to-end:
        // - `PublicAlice` appears on 1 public + 1 secret asset -> MCP must report count=1 (no count side-channel!)
        // - `SecretBob` appears ONLY on secret assets -> MCP must omit completely (0 bytes leaked!)
        let catalogURL = libURL.appendingPathComponent("catalog.sqlite")
        let personSQL = "INSERT OR REPLACE INTO people(id, name, seq, favorite, hidden) VALUES (?1, ?2, ?3, 0, 0);"
        let linkSQL = "INSERT OR REPLACE INTO asset_people(asset_id, person_id) VALUES (?1, ?2);"
        let peopleSeededOk = E2EProbeUtil.sqliteExecBatch(dbPath: catalogURL.path, statements: [
            (personSQL, [.text("p_alice"), .text("PublicAlice"), .int64(1)]),
            (personSQL, [.text("p_bob"), .text("SecretBob"), .int64(2)]),
            (linkSQL, [.text(publicRedId), .text("p_alice")]),
            (linkSQL, [.text(secretRedId), .text("p_alice")]),
            (linkSQL, [.text(secretRedId), .text("p_bob")]),
            (linkSQL, [.text(secretAuxId), .text("p_bob")]),
        ])
        _ = lib.checkpoint(truncate: true)

        // Start embedded loopback HTTP server for semantic bridge testing
        let httpStarted = appState.ingestManager.startHTTPServer(preferredPort: 0, fallbackSpan: 0, authToken: nil)
        let port = appState.ingestManager.activePort
        try E2EProbeUtil.expect(httpStarted && port > 0, "failed starting embedded HTTP server (started=\(httpStarted) port=\(port))")

        // 1) Default semantic bridge call (even when SigLIP 2 model is absent) returns clean JSON without crash.
        let defaultSemBody = (try? JSONSerialization.data(withJSONObject: ["query": "red poster", "limit": 10])) ?? Data()
        let defaultSemResp = await Task.detached(priority: .userInitiated) {
            verifySendRawHTTP(
                port: port,
                method: "POST",
                path: "/api/ai/semantic-search",
                headers: [("Content-Type", "application/json")],
                body: defaultSemBody,
                timeoutSec: 5
            )
        }.value
        let defaultSemOk = defaultSemResp != nil && (defaultSemResp?.statusCode == 200 || defaultSemResp?.statusCode == 503) && defaultSemResp?.jsonDict != nil

        // 2) Install test semantic bridge returning BOTH publicRedId and secretRedId to assert Rust-side mcp_context=true double filtering!
        appState.ingestManager.setSemanticBridgeOverrideForTest { _ in
            [
                "ok": true,
                "model": "siglip2-mock-probe",
                "items": [
                    ["id": secretRedId, "score": 0.991],
                    ["id": publicRedId, "score": 0.942],
                ],
            ]
        }

        let directSemResp = await Task.detached(priority: .userInitiated) {
            verifySendRawHTTP(
                port: port,
                method: "POST",
                path: "/api/ai/semantic-search",
                headers: [("Content-Type", "application/json")],
                body: defaultSemBody,
                timeoutSec: 5
            )
        }.value
        let directSemData = directSemResp?.jsonDict?["data"] as? [String: Any]
        let directSemItems = (directSemData?["items"] as? [[String: Any]]) ?? []
        let directSemIds = directSemItems.compactMap { $0["id"] as? String }
        let directSemBridgeOk = directSemResp?.statusCode == 200
            && directSemIds == [publicRedId]
            && (directSemResp?.bodyString.contains(secretRedId) == false)

        // 3) Spawn THIS binary (`TroveVerify`) in-place with `--mcp`!
        let mcpRequests: [[String: Any]] = [
            [
                "jsonrpc": "2.0", "id": 1, "method": "initialize",
                "params": ["protocolVersion": "2024-11-05", "capabilities": [:], "clientInfo": ["name": "P1Probe", "version": "1.0"]],
            ],
            ["jsonrpc": "2.0", "method": "notifications/initialized", "params": [:]],
            ["jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": [:]],
            ["jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": ["name": "ocr_search", "arguments": ["q": "VISIBLE_OCR_NEEDLE_2026"]]],
            ["jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": ["name": "ocr_search", "arguments": ["q": "confidential"]]],
            ["jsonrpc": "2.0", "id": 5, "method": "tools/call", "params": ["name": "people_list", "arguments": [:]]],
            ["jsonrpc": "2.0", "id": 6, "method": "tools/call", "params": ["name": "color_similar", "arguments": ["color": "#E62D26", "tolerance": 0.30]]],
            ["jsonrpc": "2.0", "id": 7, "method": "tools/call", "params": ["name": "workflow_query", "arguments": ["triage": "pick", "stacks": true]]],
            ["jsonrpc": "2.0", "id": 8, "method": "tools/call", "params": ["name": "semantic_search", "arguments": ["query": "crimson studio poster", "limit": 10]]],
            ["jsonrpc": "2.0", "id": 9, "method": "tools/call", "params": [
                "name": "item_update",
                "arguments": ["id": publicRedId, "star": 5, "tags_add": ["mcp-preview"], "dry_run": true],
            ]],
            ["jsonrpc": "2.0", "id": 10, "method": "tools/call", "params": ["name": "item_get", "arguments": ["id": publicRedId]]],
            ["jsonrpc": "2.0", "id": 11, "method": "tools/call", "params": [
                "name": "item_update",
                "arguments": ["id": publicRedId, "star": 4, "tags_add": ["mcp-applied"], "annotation": "Updated via MCP", "dry_run": false],
            ]],
            ["jsonrpc": "2.0", "id": 12, "method": "tools/call", "params": ["name": "item_get", "arguments": ["id": publicRedId]]],
            ["jsonrpc": "2.0", "id": 13, "method": "tools/call", "params": [
                "name": "item_update",
                "arguments": ["id": secretRedId, "star": 5, "dry_run": false],
            ]],
            ["jsonrpc": "2.0", "id": 14, "method": "tools/call", "params": [
                "name": "item_update",
                "arguments": ["id": "NONEXISTENTID99", "star": 5, "dry_run": false],
            ]],
            // Backward-compatibility alias verification (`list_people` -> `people_list`, `color_search` -> `color_similar`)
            ["jsonrpc": "2.0", "id": 15, "method": "tools/call", "params": ["name": "list_people", "arguments": [:]]],
            ["jsonrpc": "2.0", "id": 16, "method": "tools/call", "params": ["name": "color_search", "arguments": ["color": "#E62D26", "tolerance": 0.30]]],
        ]

        let selfBin = CommandLine.arguments[0]
        let mcpArgs = [
            "--mcp", "--lib", libURL.path, "--allow-write", "--write-mode", "direct_write",
            "--state-dir", mcpStateDir.path, "--gui-url", "http://127.0.0.1:\(port)",
        ]
        let mcpExec = await Task.detached(priority: .userInitiated) {
            E2EProbeUtil.runMCPProcess(executablePath: selfBin, arguments: mcpArgs, requests: mcpRequests)
        }.value

        func parseToolJSON(_ reqId: Int) -> (obj: [String: Any]?, text: String, isError: Bool) {
            E2EProbeUtil.parseMCPToolResult(mcpExec.responses[reqId])
        }

        let initResult = mcpExec.responses[1]?["result"] as? [String: Any]
        let serverInfo = initResult?["serverInfo"] as? [String: Any]
        let initOk = mcpExec.exitCode == 0 && (serverInfo?["name"] as? String) == "trove"

        let listedToolNames: Set<String> = {
            let res = mcpExec.responses[2]?["result"] as? [String: Any]
            let tools = (res?["tools"] as? [[String: Any]]) ?? []
            return Set(tools.compactMap { $0["name"] as? String })
        }()
        let requiredTools: Set<String> = ["ocr_search", "people_list", "color_similar", "workflow_query", "semantic_search", "item_update"]
        let toolsListOk = requiredTools.isSubset(of: listedToolNames)

        let ocrVis = parseToolJSON(3)
        let ocrVisItems = (ocrVis.obj?["items"] as? [[String: Any]]) ?? []
        let ocrVisOk = !ocrVis.isError && ocrVisItems.contains(where: { ($0["id"] as? String) == publicRedId })

        let ocrSec = parseToolJSON(4)
        let ocrSecTotal = (ocrSec.obj?["total"] as? NSNumber)?.intValue ?? -1
        let ocrSecOk = !ocrSec.isError && ocrSecTotal == 0

        let peopleRes = parseToolJSON(5)
        let peopleArr = (peopleRes.obj?["people"] as? [[String: Any]]) ?? []
        let aliceRow = peopleArr.first(where: { ($0["name"] as? String) == "PublicAlice" })
        let aliceCount = (aliceRow?["visibleAssetCount"] as? NSNumber)?.intValue
            ?? (aliceRow?["count"] as? NSNumber)?.intValue ?? -1
        let peopleOk = !peopleRes.isError && peopleArr.count == 1 && aliceCount == 1

        let colorRes = parseToolJSON(6)
        let colorItems = (colorRes.obj?["items"] as? [[String: Any]]) ?? []
        let colorIds = colorItems.compactMap { $0["id"] as? String }
        let colorOk = !colorRes.isError && colorIds.contains(publicRedId) && !colorIds.contains(secretRedId) && !colorIds.contains(publicBlueId)

        let wfRes = parseToolJSON(7)
        let wfItems = (wfRes.obj?["items"] as? [[String: Any]]) ?? []
        let wfIds = wfItems.compactMap { $0["id"] as? String }
        let wfCounts = wfRes.obj?["triageCounts"] as? [String: Any]
        let wfStacks = (wfRes.obj?["stacks"] as? [[String: Any]]) ?? []
        let wfOk = !wfRes.isError
            && wfIds == [publicRedId]
            && ((wfCounts?["pick"] as? NSNumber)?.intValue == 1)
            && wfStacks.count == 1
            && (wfStacks.first?["name"] as? String) == "PublicStack"

        let semRes = parseToolJSON(8)
        let semItems = (semRes.obj?["items"] as? [[String: Any]]) ?? []
        let semIds = semItems.compactMap { $0["id"] as? String }
        let semOk = !semRes.isError && semIds == [publicRedId]

        let dryUpd = parseToolJSON(9)
        let afterDryGet = parseToolJSON(10)
        let afterDryBrief = afterDryGet.obj?["brief"] as? [String: Any] ?? afterDryGet.obj
        let afterDryStar = (afterDryBrief?["star"] as? NSNumber)?.intValue ?? 0
        let afterDryTags = (afterDryBrief?["tags"] as? [String]) ?? []
        let dryRunOk = !dryUpd.isError
            && (dryUpd.obj?["dry_run"] as? Bool) == true
            && afterDryStar == 0
            && !afterDryTags.contains("mcp-preview")

        let realUpd = parseToolJSON(11)
        let afterRealGet = parseToolJSON(12)
        let afterRealBrief = afterRealGet.obj?["brief"] as? [String: Any] ?? afterRealGet.obj
        let afterRealStar = (afterRealBrief?["star"] as? NSNumber)?.intValue ?? 0
        let afterRealTags = (afterRealBrief?["tags"] as? [String]) ?? []
        let afterRealAnn = (afterRealBrief?["annotation"] as? String) ?? ""
        let realUpdateOk = !realUpd.isError
            && (realUpd.obj?["dry_run"] as? Bool) == false
            && afterRealStar == 4
            && afterRealTags.contains("mcp-applied")
            && afterRealAnn == "Updated via MCP"

        let secretUpd = parseToolJSON(13)
        let nonExistUpd = parseToolJSON(14)
        let zeroOracleMatch = secretUpd.text.replacingOccurrences(of: secretRedId, with: "<ID>")
            == nonExistUpd.text.replacingOccurrences(of: "NONEXISTENTID99", with: "<ID>")
        let secretUpdBlockedOk = secretUpd.isError && nonExistUpd.isError && zeroOracleMatch

        let peopleAliasRes = parseToolJSON(15)
        let peopleAliasArr = (peopleAliasRes.obj?["people"] as? [[String: Any]]) ?? []
        let colorAliasRes = parseToolJSON(16)
        let colorAliasIds = ((colorAliasRes.obj?["items"] as? [[String: Any]]) ?? []).compactMap { $0["id"] as? String }
        let compatAliasesOk = !peopleAliasRes.isError && peopleAliasArr.count == 1
            && !colorAliasRes.isError && colorAliasIds.contains(publicRedId) && !colorAliasIds.contains(secretRedId)

        // Hard 0-byte privacy leak scan:
        let neverSentSentinels = [
            secretAuxId, "secret_red", "secret_aux", "SecretVault", "SecretNested",
            "SECRET_OCR_FORBIDDEN_9999", "SecretBob", "SecretOnlyStack",
        ]
        var leakedTokens = neverSentSentinels.filter { mcpExec.rawStdout.contains($0) }

        let secretRedLeakedInQueries = mcpExec.rawStdout
            .split(separator: "\n")
            .contains { line in
                let s = String(line)
                guard s.contains(secretRedId),
                      let d = s.data(using: .utf8),
                      let obj = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
                      let idNum = obj["id"] as? NSNumber
                else { return false }
                return idNum.intValue != 13
            }
        if secretRedLeakedInQueries { leakedTokens.append(secretRedId) }
        let zeroLeakOk = leakedTokens.isEmpty

        // 4) Safe MCP client config JSON merge + `.bak` backup + corrupt-file refusal
        let cfgURL = caseDir.appendingPathComponent("mock_claude_desktop_config.json")
        let origCfgBytes = Data("""
        {
          "customFlag": true,
          "mcpServers": {
            "existing-tool": {
              "command": "/usr/local/bin/other-mcp",
              "args": ["--demo"]
            }
          }
        }
        """.utf8)
        try? origCfgBytes.write(to: cfgURL)
        var cfgMergeOk = false
        switch MCPConfigManager.writeClientConfig(
            client: .claudeDesktop,
            executablePath: "/Applications/TroveNative.app/Contents/MacOS/TroveNative",
            libraryPath: libURL.path,
            policy: .readOnly,
            targetURLOverride: cfgURL
        ) {
        case .success(let res):
            let mergedObj = (try? JSONSerialization.jsonObject(with: Data(contentsOf: cfgURL))) as? [String: Any]
            let servers = mergedObj?["mcpServers"] as? [String: Any]
            let preservedExisting = (servers?["existing-tool"] as? [String: Any])?["command"] as? String == "/usr/local/bin/other-mcp"
            let preservedCustom = (mergedObj?["customFlag"] as? Bool) == true
            let troveServer = servers?["trove"] as? [String: Any]
            let troveArgs = (troveServer?["args"] as? [String]) ?? []
            let backupMatches = res.backupURL.flatMap { try? Data(contentsOf: $0) } == origCfgBytes
            cfgMergeOk = preservedExisting && preservedCustom && troveArgs.contains("--mcp") && backupMatches
        case .failure:
            cfgMergeOk = false
        }

        let corruptURL = caseDir.appendingPathComponent("corrupt_config.json")
        try? Data("{ not valid json !!!".utf8).write(to: corruptURL)
        let corruptRejectedOk: Bool
        switch MCPConfigManager.writeClientConfig(
            client: .claudeDesktop,
            executablePath: "/Applications/TroveNative.app/Contents/MacOS/TroveNative",
            libraryPath: libURL.path,
            policy: .readOnly,
            targetURLOverride: corruptURL
        ) {
        case .success: corruptRejectedOk = false
        case .failure: corruptRejectedOk = true
        }

        let passed = fwStatsOk && peopleSeededOk && defaultSemOk && directSemBridgeOk
            && initOk && toolsListOk && ocrVisOk && ocrSecOk && peopleOk && colorOk
            && wfOk && semOk && dryRunOk && realUpdateOk && secretUpdBlockedOk && compatAliasesOk
            && zeroLeakOk && cfgMergeOk && corruptRejectedOk

        return ProbeCaseOutcome(
            passed: passed,
            detail: passed
                ? "In-place --mcp verified: initialize/tools/ocr/people_list(+list_people)/color_similar(+color_search)/workflow/semantic_search/item_update(dry_run & apply), 0-byte privacy leak, loopback bridge & safe JSON merge+.bak"
                : "fw=\(fwStatsOk) pSeed=\(peopleSeededOk) defSem=\(defaultSemOk) dirSem=\(directSemBridgeOk) init=\(initOk)(rc=\(mcpExec.exitCode)) list=\(toolsListOk) ocrV=\(ocrVisOk) ocrS=\(ocrSecOk) ppl=\(peopleOk) col=\(colorOk) alias=\(compatAliasesOk) wf=\(wfOk) sem=\(semOk) dry=\(dryRunOk) upd=\(realUpdateOk) secBlk=\(secretUpdBlockedOk) leaks=\(leakedTokens) cfg=\(cfgMergeOk) corruptRej=\(corruptRejectedOk)",
            metrics: [
                "mcp_exit_code": Int(mcpExec.exitCode),
                "leaked_token_count": leakedTokens.count,
                "hidden_folders": fwStats.mcpHiddenFolderCount,
                "hidden_assets": fwStats.mcpHiddenAssetCount,
            ]
        )
    }
}

// MARK: - Case 2: Multimodal PDF Native Text + MP4 Keyframes + BackgroundAIQueue Privacy Barrier

private func verifyOCRSourceOutcomes() throws {
    enum ReadError: Error { case unavailable }
    for mode in [OCRTextScan.Mode.firstReadable, .firstText, .mergeLines] {
        do {
            _ = try OCRTextScan.collect([0, 1], mode: mode) { index in
                if index == 0 { throw ReadError.unavailable }
                return ""
            }
            throw ProbeFailure("an empty fallback hid the earlier error")
        } catch ReadError.unavailable {}
        let recovered = try OCRTextScan.collect([0, 1], mode: mode) { index in
            if index == 0 { throw ReadError.unavailable }
            return "recovered"
        }
        let missing = try OCRTextScan.collect([0, 1], mode: mode) { $0 == 0 ? nil : "" }
        let empty = try OCRTextScan.collect([0, 1], mode: mode) { _ in "" }
        try E2EProbeUtil.expect(recovered == "recovered" && missing == nil && empty == "", "incorrect OCR outcome for \(mode)")
        do {
            _ = try OCRTextScan.collect([0, 1], mode: mode) { index in
                if index == 0 { throw CancellationError() }
                return "unexpected"
            }
            throw ProbeFailure("cancelled OCR continued reading")
        } catch is CancellationError {}
    }
    let pdf = try OCRTextScan.collect(["", "thumbnail"], mode: .firstReadable) { $0 }
    let image = try OCRTextScan.collect(["", "thumbnail"], mode: .firstText) { $0 }
    let video = try OCRTextScan.collect([0, 1, 2], mode: .mergeLines) { index in
        if index == 1 { throw ReadError.unavailable }
        return index == 0 ? "A\nB" : " B \nC"
    }
    try E2EProbeUtil.expect(pdf == "" && image == "thumbnail" && video == "A\nB\nC", "OCR source ordering or subtitle deduplication changed")
}

@MainActor
private func runP1MultimodalPDFVideoAndBackgroundAIQueue(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "p1", name: "p1_multimodal_pdf_video_and_bg_ai_queue_privacy") {
        let caseDir = try E2EProbeUtil.makeTempDir("p1_multimodal_probe", under: tempRoot)
        let libURL = caseDir.appendingPathComponent("MultimodalVault.trovelib", isDirectory: true)
        let seedsDir = try E2EProbeUtil.makeTempDir("Seeds", under: caseDir)

        // 1. Synthesize 2-page PDF with real CoreText selectable text
        let allowedPDF = seedsDir.appendingPathComponent("allowed_brief.pdf")
        let privatePDF = seedsDir.appendingPathComponent("private_brief.pdf")
        let page1Marker = "TROVE_PDF_NATIVE_TEXT_PAGE1_ALPHA"
        let page2Marker = "TROVE_PDF_NATIVE_TEXT_PAGE2_BETA"
        try E2EProbeUtil.expect(
            p1WriteSyntheticMultiPagePDF(to: allowedPDF, pages: [page1Marker, page2Marker])
                && p1WriteSyntheticMultiPagePDF(to: privatePDF, pages: ["PRIVATE_NO_AI_PAGE1_SECRET", "PRIVATE_NO_AI_PAGE2_SECRET"]),
            "failed synthesizing 2-page PDF fixtures"
        )

        let extractedPDFText = AICoreMLSupport.extractPDFText(url: allowedPDF, maxPages: 20) ?? ""
        let pdfTextOk = extractedPDFText.contains(page1Marker) && extractedPDFText.contains(page2Marker)
        let pdfPageCG = AICoreMLSupport.renderPDFPage(url: allowedPDF, pageIndex: 0, maxDimension: 512)
        let pdfRenderOk = (pdfPageCG?.width ?? 0) > 0 && (pdfPageCG?.height ?? 0) > 0
        let visionPDFText = (try? VisionIntelligence.recognizeTextSync(imagePath: allowedPDF.path)) ?? ""
        let visionPDFOk = visionPDFText.contains(page1Marker) && visionPDFText.contains(page2Marker)

        // 2. Synthesize 1.0s H.264 MP4 and assert multi-keyframe extraction
        let mp4URL = seedsDir.appendingPathComponent("sample_clip.mp4")
        let videoWritten = await E2EProbeUtil.writeSyntheticMP4(to: mp4URL, width: 160, height: 120, frameCount: 30, fps: 30)
        let keyframes = videoWritten
            ? await Task.detached(priority: .userInitiated) {
                AICoreMLSupport.extractVideoKeyframes(url: mp4URL, maxCount: 3, maxDimension: 256, timeoutSeconds: 8.0)
            }.value
            : []
        let videoKeyframesOk = videoWritten && keyframes.count >= 2 && keyframes.allSatisfy { $0.width > 0 && $0.height > 0 }

        // 3. Face recognition extended formats (RAW + PSD)
        let faceExtsOk = FaceRecognitionEngine.supportedFaceExts.contains("psd")
            && FaceRecognitionEngine.supportedFaceExts.contains("dng")

        // 4. BackgroundAIQueue privacy guard (processes allowed PDF, skips ai_indexing_allowed=0 PDF, never starts model downloads)
        let (appState, lib) = try await E2EProbeUtil.openManagedAppState(at: libURL, name: "MultimodalVault", timeout: 5.0)
        defer {
            appState.backgroundAIQueue.cancelAll()
            appState.shutdownSession(synchronousCheckpoint: true)
        }

        let allowedFolderId = E2EProbeUtil.extractId(from: lib.runAction(
            name: "folder.create", params: ["name": "AllowedAI"], dryRun: false, journalDir: appState.journalDir
        ))
        let privateFolderId = E2EProbeUtil.extractId(from: lib.runAction(
            name: "folder.create", params: ["name": "PrivateNoAI"], dryRun: false, journalDir: appState.journalDir
        ))

        let impRes = lib.runAction(
            name: "import.files",
            params: ["paths": [allowedPDF.path, privatePDF.path]],
            dryRun: false,
            journalDir: appState.journalDir
        )
        try E2EProbeUtil.expect((impRes?["status"] as? String) == "success" && lib.itemCount == 2, "failed importing PDFs: count=\(lib.itemCount)")

        var idByName: [String: String] = [:]
        for i in 0..<lib.itemCount {
            if let b = lib.itemBrief(itemIdx: UInt32(i)) { idByName[b.name] = b.id }
        }
        let allowedId = try E2EProbeUtil.unwrap(idByName["allowed_brief"], "missing PDF item IDs: \(idByName)")
        let privateId = try E2EProbeUtil.unwrap(idByName["private_brief"], "missing PDF item IDs: \(idByName)")

        _ = lib.updateItems(ids: [allowedId], spec: ["addFolders": [allowedFolderId]], journalDir: appState.journalDir)
        _ = lib.updateItems(ids: [privateId], spec: ["addFolders": [privateFolderId]], journalDir: appState.journalDir)
        appState.refreshSummary()

        appState.setFolderPrivacy(folderId: privateFolderId, aiIndexingAllowed: false, mcpVisible: true)
        let privReady = await E2EProbeUtil.waitUntil(timeout: 5.0) {
            !appState.effectiveFolderPrivacy(for: privateFolderId).aiIndexingAllowed
        }

        let bgQueue = appState.backgroundAIQueue
        bgQueue.resetForLibraryChange()
        bgQueue.isEnabled = true
        bgQueue.isPaused = false
        bgQueue.autoOCREnabled = true
        bgQueue.autoSemanticEnabled = false
        bgQueue.autoFaceEnabled = false
        bgQueue.throttleNanoseconds = 5_000_000

        bgQueue.enqueue(itemIds: [allowedId, privateId], appState: appState)
        let drained = await bgQueue.waitUntilIdle(timeoutSeconds: 15.0)

        let allowedOCROk = (appState.extendedMeta.ocrCache[allowedId]?.contains(page1Marker) == true)
            && (appState.extendedMeta.ocrCache[allowedId]?.contains(page2Marker) == true)
        let privateSkippedOk = appState.extendedMeta.ocrCache[privateId] == nil
            && bgQueue.skippedPrivacySessionCount >= 1
            && bgQueue.processedSessionCount >= 1
        let noDownloadModalOk = !appState.aiModels.downloadProgress.isActive

        // The inspector must distinguish a blocked or unreadable item from a
        // completed scan with no text. Neither failure may stamp an empty result.
        let allowedIdx = try E2EProbeUtil.unwrap(appState.itemIndex(forItemId: allowedId), "allowed PDF missing")
        let privateIdx = try E2EProbeUtil.unwrap(appState.itemIndex(forItemId: privateId), "private PDF missing")
        let manualText = await appState.vision.recognizeSingleItemOCR(itemIdx: allowedIdx, appState: appState)
        try E2EProbeUtil.expect(manualText?.contains(page2Marker) == true, "inspector did not return PDF text")
        appState.toastHud.dismissAllToasts()
        let blocked = await appState.vision.recognizeSingleItemOCR(itemIdx: privateIdx, appState: appState)
        let privacyMessage = appState.toastHud.toastMessage
        try E2EProbeUtil.expect(blocked == nil && privacyMessage != nil
            && appState.extendedMeta.ocrEmptyCache[privateId] == nil && appState.extendedMeta.ocrCache[privateId] == nil,
            "private item produced a manual OCR result")
        appState.createVirtualAsset(kind: .markdownNote, name: "No local media", bodyText: "Text only")
        let added = await E2EProbeUtil.waitUntil(timeout: 5.0) { lib.itemCount == 3 }
        try E2EProbeUtil.expect(added, "missing virtual item")
        let noteID = try E2EProbeUtil.unwrap(lib.allItemIds().first { $0 != allowedId && $0 != privateId }, "missing note ID")
        let noteIdx = try E2EProbeUtil.unwrap(appState.itemIndex(forItemId: noteID), "missing note index")
        appState.toastHud.dismissAllToasts()
        let unreadable = await appState.vision.recognizeSingleItemOCR(itemIdx: noteIdx, appState: appState)
        try E2EProbeUtil.expect(unreadable == nil && appState.toastHud.toastQueue.last?.severity == .warning
            && appState.toastHud.toastMessage != privacyMessage && appState.extendedMeta.ocrEmptyCache[noteID] == nil
            && appState.vision.singleOCRItemIdx == nil, "unreadable source needs a distinct retryable warning")
        let sourceWarning = appState.toastHud.toastQueue.last?.severity == .warning
        try verifyOCRSourceOutcomes()

        // Mix a new readable document with a damaged file. A second run must
        // retry only the damaged file, even with a cached and a private PDF.
        bgQueue.isEnabled = false
        let newPDF = seedsDir.appendingPathComponent("readable.pdf")
        let brokenPDF = seedsDir.appendingPathComponent("broken.pdf")
        let newMarker = "TROVE_NEW_TEXT_IN_PARTIAL_BATCH"
        try E2EProbeUtil.expect(p1WriteSyntheticMultiPagePDF(to: newPDF, pages: [newMarker]), "missing batch PDF")
        try Data("%PDF-1.4\ntruncated".utf8).write(to: brokenPDF)
        _ = lib.runAction(name: "import.files", params: ["paths": [newPDF.path, brokenPDF.path]],
                          dryRun: false, journalDir: appState.journalDir)
        for i in 0..<lib.itemCount {
            if let b = lib.itemBrief(itemIdx: UInt32(i)) { idByName[b.name] = b.id }
        }
        let newID = try E2EProbeUtil.unwrap(idByName["readable"], "missing new PDF")
        let brokenID = try E2EProbeUtil.unwrap(idByName["broken"], "missing damaged PDF")
        var counts: [Int] = []
        for expected in [2, 1] {
            appState.toastHud.dismissAllToasts()
            appState.vision.runOCR(appState: appState, allLibrary: true)
            let finished = await E2EProbeUtil.waitUntil(timeout: 12) { !appState.vision.isIndexingOCR }
            counts.append(appState.vision.ocrProcessedCount)
            try E2EProbeUtil.expect(finished && counts.last == expected
                && appState.toastHud.toastQueue.last?.severity == .warning
                && appState.extendedMeta.ocrCache[newID]?.contains(newMarker) == true
                && appState.extendedMeta.ocrCache[privateId] == nil
                && appState.extendedMeta.ocrCache[brokenID] == nil && appState.extendedMeta.ocrEmptyCache[brokenID] == nil,
                "OCR failure was hidden or not retryable (processed \(counts), finished \(finished))")
        }

        let markers = (0..<4).map { "TROVE_BUFFERED_PDF_\($0)" }
        let files = try markers.map { marker in
            let url = seedsDir.appendingPathComponent(marker + ".pdf")
            try E2EProbeUtil.expect(p1WriteSyntheticMultiPagePDF(to: url, pages: [marker]), "missing buffered PDF")
            return url.path
        }
        _ = lib.runAction(name: "import.files", params: ["paths": files], dryRun: false, journalDir: appState.journalDir)
        for i in 0..<lib.itemCount {
            if let b = lib.itemBrief(itemIdx: UInt32(i)) { idByName[b.name] = b.id }
        }
        let ids = try markers.map { try E2EProbeUtil.unwrap(idByName[$0], "missing buffered item") }
        let before = appState.extendedMeta.revision
        bgQueue.isEnabled = true
        bgQueue.enqueue(itemIds: ids + [privateId], appState: appState)
        let flushed = await bgQueue.waitUntilIdle(timeoutSeconds: 15)
        let commits = appState.extendedMeta.revision - before
        try E2EProbeUtil.expect(flushed && appState.extendedMeta.ocrCache[privateId] == nil &&
            zip(ids, markers).allSatisfy { appState.extendedMeta.ocrCache[$0.0]?.contains($0.1) == true },
            "pending text lost during queue drain or written to a private item")
        bgQueue.isEnabled = false

        var rasterMatches: [Bool] = []
        var rasterFailures = 0
        if CommandLine.arguments.contains("--image-ocr") {
            // Render to PNG first. No selectable PDF text can satisfy this test.
            let labels = ["Batch Review", "批量整理"]
            var images: [URL] = []
            for (i, label) in labels.enumerated() {
                let pdf = seedsDir.appendingPathComponent("print-\(i).pdf")
                let png = seedsDir.appendingPathComponent("scan-\(i).png")
                try E2EProbeUtil.expect(p1WriteSyntheticMultiPagePDF(to: pdf, pages: [label]), "missing printed page")
                let image = try E2EProbeUtil.unwrap(AICoreMLSupport.renderPDFPage(url: pdf, pageIndex: 0, maxDimension: 1400), "missing raster")
                let data = try E2EProbeUtil.unwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]), "missing PNG data")
                try data.write(to: png)
                images.append(png)
            }
            _ = lib.runAction(name: "import.files", params: ["paths": images.map(\.path)],
                              dryRun: false, journalDir: appState.journalDir)
            for i in 0..<lib.itemCount {
                if let b = lib.itemBrief(itemIdx: UInt32(i)) { idByName[b.name] = b.id }
            }
            for i in [0, 1, 0, 1, 0, 1] {
                let id = try E2EProbeUtil.unwrap(idByName["scan-\(i)"], "missing raster in library")
                let index = try E2EProbeUtil.unwrap(appState.itemIndex(forItemId: id), "missing raster index")
                let previous = appState.extendedMeta.ocrCache[id]
                appState.toastHud.dismissAllToasts()
                let read = await appState.vision.recognizeSingleItemOCR(itemIdx: index, appState: appState)
                if read == nil {
                    rasterFailures += 1
                    try E2EProbeUtil.expect(appState.toastHud.toastQueue.last?.severity == .warning
                        && appState.extendedMeta.ocrCache[id] == previous && appState.extendedMeta.ocrEmptyCache[id] == nil
                        && appState.vision.singleOCRItemIdx == nil, "failed raster scan changed the cache or disabled retry")
                }
                let expected = labels[i].filter { !$0.isWhitespace }
                rasterMatches.append(read?.filter { !$0.isWhitespace }.contains(expected) == true)
            }
        }

        let passed = rasterMatches.allSatisfy { $0 } && pdfTextOk && pdfRenderOk && visionPDFOk && videoKeyframesOk && faceExtsOk
            && privReady && drained && allowedOCROk && privateSkippedOk && noDownloadModalOk

        return ProbeCaseOutcome(
            passed: passed,
            detail: passed
                ? "Multimodal AI verified: 2-page PDF native text & render, MP4 \(keyframes.count) keyframes, BackgroundAIQueue indexed allowed PDF and skipped ai_indexing_allowed=0 without model popups"
                : "raster=\(rasterMatches) failures=\(rasterFailures) pdfText=\(pdfTextOk) pdfRender=\(pdfRenderOk) visPDF=\(visionPDFOk) mp4=\(videoKeyframesOk)(frames=\(keyframes.count)) faceExts=\(faceExtsOk) priv=\(privReady) drained=\(drained) allowOCR=\(allowedOCROk) privSkip=\(privateSkippedOk)(skip=\(bgQueue.skippedPrivacySessionCount),proc=\(bgQueue.processedSessionCount)) noDL=\(noDownloadModalOk)",
            metrics: [
                "video_keyframes": keyframes.count,
                "manual_ocr_pdf": manualText?.contains(page2Marker) == true,
                "manual_ocr_privacy": blocked == nil && privacyMessage != nil,
                "manual_ocr_source_warning": sourceWarning,
                "ocr_batch_and_retry_counts": counts,
                "background_ocr_batch_size": ids.count,
                "background_ocr_publications": commits,
                "language": TroveL10n.activeLanguageCode,
                "raster_retryable_failures": rasterFailures,
                "raster_ocr_matches": rasterMatches,
                "bg_processed": bgQueue.processedSessionCount,
                "bg_skipped_privacy": bgQueue.skippedPrivacySessionCount,
            ]
        )
    }
}

// MARK: - Case 3: HTTP Range Byte-Level Resumption (206) & Streaming SHA-256 Verification

@MainActor
private func runP1HTTPRangeResumeAndSHA256Verify(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "p1", name: "p1_http_range_resume_and_sha256_verify") {
        let caseDir = try E2EProbeUtil.makeTempDir("p1_range_resume", under: tempRoot)
        let fm = FileManager.default

        // 256 KiB deterministic payload with binary non-HTML header
        let totalBytes = 256 * 1024
        let splitPoint = 128 * 1024
        var payload = Data(count: totalBytes)
        payload.withUnsafeMutableBytes { raw in
            guard let buf = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            buf[0] = 0x54; buf[1] = 0x52; buf[2] = 0x56; buf[3] = 0x01
            for i in 4..<totalBytes {
                buf[i] = UInt8((i &* 31 &+ (i >> 7) &+ 17) & 0xFF)
            }
        }
        let expectedSHA = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()

        var corruptPayload = payload
        corruptPayload[totalBytes / 2] ^= 0xFF

        let refURL = caseDir.appendingPathComponent("reference.bin")
        try? payload.write(to: refURL)
        let shaHelperOk = (try? AIModelManager.sha256Hex(of: refURL)) == expectedSHA

        let server = VerifyLoopbackHTTPServer()
        server.register(
            path: "/weights.bin",
            contentType: "application/octet-stream",
            body: payload,
            supportRange: true,
            firstAttemptCutBytes: splitPoint
        )
        server.register(
            path: "/corrupt.bin",
            contentType: "application/octet-stream",
            body: corruptPayload
        )
        try E2EProbeUtil.expect(server.start() && server.port > 0, "failed starting local Range HTTP mock server")
        defer { server.stop() }

        let destURL = caseDir.appendingPathComponent("model_weights.bin")
        let partURL = destURL.appendingPathExtension("part")
        let weightsURL = URL(string: "http://127.0.0.1:\(server.port)/weights.bin")!
        let corruptURL = URL(string: "http://127.0.0.1:\(server.port)/corrupt.bin")!

        // Attempt 1: Server sends 200 with Content-Length=262144 then disconnects at 131072 bytes.
        var attempt1Failed = false
        do {
            _ = try await AIModelManager.downloadSingleFile(
                url: weightsURL,
                dest: destURL,
                minBytes: 1024,
                expectedSHA256: expectedSHA,
                bypassProxy: true
            )
        } catch {
            attempt1Failed = true
        }
        let partAttrs = try? fm.attributesOfItem(atPath: partURL.path)
        let partSizeAfterDrop = (partAttrs?[.size] as? Int64) ?? 0
        let attempt1Ok = attempt1Failed && partSizeAfterDrop == Int64(splitPoint) && !fm.fileExists(atPath: destURL.path)

        // Attempt 2: Resumes from .part with `Range: bytes=131072-`, receives `206 Partial Content`, verifies SHA-256!
        var attempt2Bytes: Int64 = 0
        var attempt2Err = ""
        do {
            attempt2Bytes = try await AIModelManager.downloadSingleFile(
                url: weightsURL,
                dest: destURL,
                minBytes: 1024,
                expectedSHA256: expectedSHA,
                bypassProxy: true
            )
        } catch {
            attempt2Err = error.localizedDescription
        }

        let finalData = try? Data(contentsOf: destURL)
        let finalSHA = try? AIModelManager.sha256Hex(of: destURL)
        let stats = server.snapshotStats()
        let attempt2Ok = attempt2Bytes == Int64(totalBytes)
            && finalData == payload
            && finalSHA == expectedSHA
            && !fm.fileExists(atPath: partURL.path)
            && stats.saw206
            && stats.lastRangeHeader == "bytes=\(splitPoint)-"

        // Attempt 3: Corrupt bytes MUST fail SHA-256 verification and delete `.part`
        let corruptDest = caseDir.appendingPathComponent("corrupt_weights.bin")
        let corruptPart = corruptDest.appendingPathExtension("part")
        var corruptRejected = false
        do {
            _ = try await AIModelManager.downloadSingleFile(
                url: corruptURL,
                dest: corruptDest,
                minBytes: 1024,
                expectedSHA256: expectedSHA,
                bypassProxy: true
            )
        } catch {
            corruptRejected = true
        }
        let corruptCleanOk = corruptRejected && !fm.fileExists(atPath: corruptDest.path) && !fm.fileExists(atPath: corruptPart.path)

        let passed = shaHelperOk && attempt1Ok && attempt2Ok && corruptCleanOk
        return ProbeCaseOutcome(
            passed: passed,
            detail: passed
                ? "HTTP Range resume + SHA-256 verified: drop @ \(splitPoint)B -> Range: bytes=\(splitPoint)- (206) -> \(totalBytes)B exact SHA-256 match + corrupt payload rejected"
                : "shaHelper=\(shaHelperOk) att1=\(attempt1Ok)(part=\(partSizeAfterDrop)) att2=\(attempt2Ok)(bytes=\(attempt2Bytes),err=\(attempt2Err),206=\(stats.saw206),range=\(stats.lastRangeHeader)) corrupt=\(corruptCleanOk)",
            metrics: [
                "total_bytes": totalBytes,
                "resumed_from_bytes": Int(partSizeAfterDrop),
                "server_requests": stats.requestCount,
            ]
        )
    }
}

// MARK: - Case 4: Display P3 Color Space Unification, L0 v2 Cache Upgrade & Safe HDR Toggle

private func verifyL0AstcTopLeftOrientation(device: MTLDevice) -> Bool {
    let w = 16
    let h = 16
    var bgra = [UInt8](repeating: 0, count: w * h * 4)
    for y in 0..<h {
        for x in 0..<w {
            let i = (y * w + x) * 4
            if y < h / 2 {
                bgra[i] = 0; bgra[i + 1] = 0; bgra[i + 2] = 255; bgra[i + 3] = 255
            } else {
                bgra[i] = 255; bgra[i + 1] = 0; bgra[i + 2] = 0; bgra[i + 3] = 255
            }
        }
    }
    guard let payload = AtlasTileRasterizer.encodeASTC8x8Payload(bgra: bgra, width: w, height: h) else {
        return false
    }
    let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .astc_8x8_srgb, width: w, height: h, mipmapped: false)
    td.usage = [.shaderRead]
    let msl = """
    #include <metal_stdlib>
    using namespace metal;
    kernel void verifyAstcOrient(texture2d<float> t [[texture(0)]], device float4 *out [[buffer(0)]]) {
        constexpr sampler s(filter::nearest);
        out[0] = t.sample(s, float2(0.25, 0.1));
        out[1] = t.sample(s, float2(0.25, 0.9));
    }
    """
    guard let tex = device.makeTexture(descriptor: td),
          let lib = try? device.makeLibrary(source: msl, options: nil),
          let fn = lib.makeFunction(name: "verifyAstcOrient"),
          let pso = try? device.makeComputePipelineState(function: fn),
          let outBuf = device.makeBuffer(length: MemoryLayout<SIMD4<Float>>.stride * 2, options: .storageModeShared),
          let cq = device.makeCommandQueue(),
          let cb = cq.makeCommandBuffer(),
          let enc = cb.makeComputeCommandEncoder()
    else { return false }

    payload.withUnsafeBytes { raw in
        if let base = raw.baseAddress {
            tex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: base, bytesPerRow: (w / 8) * 16)
        }
    }
    enc.setComputePipelineState(pso)
    enc.setTexture(tex, index: 0)
    enc.setBuffer(outBuf, offset: 0, index: 0)
    enc.dispatchThreads(MTLSize(width: 1, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 1, height: 1, depth: 1))
    enc.endEncoding()
    cb.commit()
    cb.waitUntilCompleted()
    let res = outBuf.contents().bindMemory(to: SIMD4<Float>.self, capacity: 2)
    let topRed = res[0].x > 0.8 && res[0].z < 0.2
    let botBlue = res[1].z > 0.8 && res[1].x < 0.2
    return topRed && botBlue
}

private func verifyL0Bc7TopLeftOrientationAndReadback(device: MTLDevice) -> Bool {
    guard TroveMetalCapabilities.supportsBC7(for: device),
          L0AstcAtlasStore.bc7BinMagic == 0x544C4234
    else { return false }

    let cellPx = 64
    let mipCount = 4
    var bgra = [UInt8](repeating: 0, count: cellPx * cellPx * 4)
    for y in 0..<cellPx {
        for x in 0..<cellPx {
            let i = (y * cellPx + x) * 4
            if y < cellPx / 2 {
                if x < cellPx / 2 {
                    // Top-left quadrant: pure Red (BGRA: 0, 0, 255, 255)
                    bgra[i] = 0; bgra[i + 1] = 0; bgra[i + 2] = 255; bgra[i + 3] = 255
                } else {
                    // Top-right quadrant: pure Green (BGRA: 0, 255, 0, 255)
                    bgra[i] = 0; bgra[i + 1] = 255; bgra[i + 2] = 0; bgra[i + 3] = 255
                }
            } else {
                // Bottom half: pure Blue (BGRA: 255, 0, 0, 255)
                bgra[i] = 255; bgra[i + 1] = 0; bgra[i + 2] = 0; bgra[i + 3] = 255
            }
        }
    }

    guard let mipChain = AtlasTileRasterizer.encodeBC7MipChain(bgra: bgra, cellPx: cellPx, mipCount: mipCount),
          mipChain.count == 5440,
          mipChain.count == AtlasTileRasterizer.expectedTotalBC7Bytes(cellPx: cellPx, mipCount: mipCount)
    else { return false }

    let uploadMode = TroveMetalCapabilities.cpuUploadTextureStorageMode(for: device)
    let srcDesc = MTLTextureDescriptor.texture2DDescriptor(
        pixelFormat: .bc7_rgbaUnorm_srgb,
        width: cellPx,
        height: cellPx,
        mipmapped: true
    )
    srcDesc.mipmapLevelCount = mipCount
    srcDesc.usage = [.shaderRead]
    srcDesc.storageMode = uploadMode

    let dstDesc = MTLTextureDescriptor.texture2DDescriptor(
        pixelFormat: .bgra8Unorm_srgb,
        width: cellPx,
        height: cellPx,
        mipmapped: false
    )
    dstDesc.usage = [.renderTarget, .shaderRead]
    dstDesc.storageMode = uploadMode

    let msl = """
    #include <metal_stdlib>
    using namespace metal;
    struct Bc7VerifyOut {
        float4 position [[position]];
        float2 uv;
    };
    vertex Bc7VerifyOut verifyBc7Vert(uint vid [[vertex_id]]) {
        const float2 pos[3] = {
            float2(-1.0,  1.0),
            float2( 3.0,  1.0),
            float2(-1.0, -3.0)
        };
        const float2 uv[3] = {
            float2(0.0, 0.0),
            float2(2.0, 0.0),
            float2(0.0, 2.0)
        };
        Bc7VerifyOut out;
        out.position = float4(pos[vid], 0.0, 1.0);
        out.uv = uv[vid];
        return out;
    }
    fragment float4 verifyBc7Frag(
        Bc7VerifyOut in [[stage_in]],
        texture2d<float> t [[texture(0)]]
    ) {
        constexpr sampler s(filter::nearest, address::clamp_to_edge);
        return t.sample(s, in.uv);
    }
    """

    let rpd = MTLRenderPipelineDescriptor()
    guard let srcTex = device.makeTexture(descriptor: srcDesc),
          let dstTex = device.makeTexture(descriptor: dstDesc),
          let lib = try? device.makeLibrary(source: msl, options: nil),
          let vFn = lib.makeFunction(name: "verifyBc7Vert"),
          let fFn = lib.makeFunction(name: "verifyBc7Frag")
    else { return false }

    rpd.vertexFunction = vFn
    rpd.fragmentFunction = fFn
    rpd.colorAttachments[0].pixelFormat = .bgra8Unorm_srgb

    guard let pso = try? device.makeRenderPipelineState(descriptor: rpd),
          let cq = device.makeCommandQueue(),
          let cb = cq.makeCommandBuffer()
    else { return false }

    mipChain.withUnsafeBytes { raw in
        guard let base = raw.baseAddress else { return }
        var offset = 0
        var dim = cellPx
        for mip in 0..<mipCount {
            let bx = (dim + 3) / 4
            let by = (dim + 3) / 4
            let bpr = bx * 16
            let sliceBytes = bpr * by
            guard offset + sliceBytes <= mipChain.count else { break }
            srcTex.replace(
                region: MTLRegionMake2D(0, 0, dim, dim),
                mipmapLevel: mip,
                withBytes: base.advanced(by: offset),
                bytesPerRow: bpr
            )
            offset += sliceBytes
            dim = max(4, dim / 2)
        }
    }

    let pass = MTLRenderPassDescriptor()
    pass.colorAttachments[0].texture = dstTex
    pass.colorAttachments[0].loadAction = .clear
    pass.colorAttachments[0].storeAction = .store
    pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)

    guard let enc = cb.makeRenderCommandEncoder(descriptor: pass) else { return false }
    enc.setRenderPipelineState(pso)
    enc.setFragmentTexture(srcTex, index: 0)
    enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
    enc.endEncoding()

    let syncBefore = TroveMetalCapabilities.managedReadbackSyncCount
    TroveMetalCapabilities.synchronizeForCPUReadback(texture: dstTex, on: cb)
    cb.commit()
    cb.waitUntilCompleted()

    guard cb.status == .completed,
          TroveMetalCapabilities.managedReadbackSyncCount > syncBefore
    else { return false }

    let bpr = cellPx * 4
    var readback = [UInt8](repeating: 0, count: cellPx * bpr)
    readback.withUnsafeMutableBytes { raw in
        if let base = raw.baseAddress {
            dstTex.getBytes(base, bytesPerRow: bpr, from: MTLRegionMake2D(0, 0, cellPx, cellPx), mipmapLevel: 0)
        }
    }

    func pixel(_ x: Int, _ y: Int) -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8) {
        let o = y * bpr + x * 4
        return (r: readback[o + 2], g: readback[o + 1], b: readback[o], a: readback[o + 3])
    }

    let tl = pixel(16, 16)
    let tr = pixel(48, 16)
    let bl = pixel(16, 48)
    let topLeftRed = tl.r > 220 && tl.g < 30 && tl.b < 30 && tl.a > 240
    let topRightGreen = tr.g > 220 && tr.r < 30 && tr.b < 30 && tr.a > 240
    let botBlue = bl.b > 220 && bl.r < 30 && bl.g < 30 && bl.a > 240
    return topLeftRed && topRightGreen && botBlue
}

@MainActor
private func runP1DisplayP3UnificationL0V2AndHDRToggle(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "p1", name: "p1_display_p3_unification_l0_v2_and_hdr_toggle") {
        let caseDir = try E2EProbeUtil.makeTempDir("p1_p3_hdr_probe", under: tempRoot)

        let atlasP3Ok = AtlasTileRasterizer.rasterColorSpaceName == CGColorSpace.displayP3
        let skimP3Ok = VideoSkimCache.rasterColorSpaceName == CGColorSpace.displayP3
        let l0V2Ok = L0AstcAtlasStore.cacheFormatVersion >= 2

        let appState = AppState()
        appState.isLiveUITestMode = true
        appState.enableHDRPreview = false
        let toggleOffOk = !appState.enableHDRPreview
        appState.enableHDRPreview = true
        let toggleOnOk = appState.enableHDRPreview
        appState.enableHDRPreview = false
        let stateToggleOk = toggleOffOk && toggleOnOk && !appState.enableHDRPreview

        var metalOk = false
        var l0OrientationOk = false
        var usedBC7Backend = false
        var rendererHDROk = false
        var pipelineHDROk = false
        var hostViewOk = false
        var headroomVal: Double = 1.0

        if let device = TroveMetalCapabilities.sharedDevice {
            metalOk = true
            if TroveMetalCapabilities.supportsASTC(for: device) {
                l0OrientationOk = verifyL0AstcTopLeftOrientation(device: device)
            } else {
                usedBC7Backend = true
                l0OrientationOk = verifyL0Bc7TopLeftOrientationAndReadback(device: device)
            }
            let pipeline = MediaDecodePipeline(
                device: device,
                maxEntries: 32,
                maxBytes: 16 * 1024 * 1024,
                diskCacheDir: caseDir.appendingPathComponent("thumbcache", isDirectory: true)
            )
            pipeline.setHDRDecodeEnabled(true)
            let decodeOn = pipeline.enableHDRDecode
            pipeline.setHDRDecodeEnabled(false)
            pipelineHDROk = decodeOn && !pipeline.enableHDRDecode

            if let renderer = MetalWallRenderer(device: device) {
                let sdrDefault = renderer.activeColorPixelFormat == .bgra8Unorm_srgb
                let enabledHDR = renderer.setHDRMode(true)
                let hdrFormatOk = enabledHDR && renderer.activeColorPixelFormat == .rgba16Float
                _ = renderer.setHDRMode(false)
                let backToSDR = renderer.activeColorPixelFormat == .bgra8Unorm_srgb
                rendererHDROk = sdrDefault && hdrFormatOk && backToSDR
            }

            let hostView = MetalWallHostView(appState: appState, pipeline: pipeline)
            hostView.frame = NSRect(x: 0, y: 0, width: 640, height: 480)
            let layerP3Ok = hostView.canvasView.metalLayer.colorspace?.name == CGColorSpace.displayP3
            headroomVal = Double(hostView.screenMaxEDRHeadroom)
            appState.enableHDRPreview = true
            hostView.syncHDRMode(enabled: true)
            appState.enableHDRPreview = false
            hostView.syncHDRMode(enabled: false)
            hostViewOk = layerP3Ok && headroomVal >= 1.0 && !hostView.isEDRActive
            hostView.teardownForRemoval()
        }

        let passed = atlasP3Ok && skimP3Ok && l0V2Ok && stateToggleOk && metalOk && l0OrientationOk && rendererHDROk && pipelineHDROk && hostViewOk
        let backendLabel = usedBC7Backend ? "BC7 Mode 6" : "ASTC"
        return ProbeCaseOutcome(
            passed: passed,
            detail: passed
                ? "Display P3 unified (Atlas/VideoSkim/MetalLayer), L0 \(backendLabel) v\(L0AstcAtlasStore.cacheFormatVersion) top-left orientation verified, MetalWallRenderer rgba16Float HDR pipeline & offscreen MetalWallHostView toggle verified"
                : "atlasP3=\(atlasP3Ok) skimP3=\(skimP3Ok) l0V2=\(l0V2Ok)(v\(L0AstcAtlasStore.cacheFormatVersion)) l0Orient(\(backendLabel))=\(l0OrientationOk) stateToggle=\(stateToggleOk) metal=\(metalOk) rendHDR=\(rendererHDROk) pipeHDR=\(pipelineHDROk) host=\(hostViewOk)(edr=\(headroomVal))",
            metrics: [
                "l0_cache_version": Int(L0AstcAtlasStore.cacheFormatVersion),
                "l0_backend": usedBC7Backend ? "bc7" : "astc",
                "screen_max_edr_headroom": headroomVal,
            ]
        )
    }
}

// MARK: - Case 5: Multi-Window Parallel Libraries + Moodboard Polish & Floating PureRef NSPanel

@MainActor
private func runP1MultiWindowSessionsAndFloatingMoodboard(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "p1", name: "p1_multiwindow_sessions_and_floating_moodboard") {
        let caseDir = try E2EProbeUtil.makeTempDir("p1_multiwindow_moodboard", under: tempRoot)
        let seedsA = try E2EProbeUtil.makeTempDir("SeedsA", under: caseDir)
        let seedsB = try E2EProbeUtil.makeTempDir("SeedsB", under: caseDir)
        let libAURL = try E2EProbeUtil.makeTempManagedLib(under: caseDir, name: "WindowA")
        let libBURL = try E2EProbeUtil.makeTempManagedLib(under: caseDir, name: "WindowB")

        var pathsA: [String] = []
        for i in 0..<2 {
            let u = seedsA.appendingPathComponent("a_\(i).png")
            _ = E2EProbeUtil.writeSyntheticImage(to: u, width: 120, height: 90, r: UInt8(60 + i * 70), g: 130, b: 210, type: .png)
            pathsA.append(u.path)
        }
        var pathsB: [String] = []
        for i in 0..<3 {
            let u = seedsB.appendingPathComponent("b_\(i).png")
            _ = E2EProbeUtil.writeSyntheticImage(to: u, width: 140, height: 100, r: 220, g: UInt8(70 + i * 50), b: 95, type: .png)
            pathsB.append(u.path)
        }

        // Seed items into both libraries before opening them concurrently in two independent window sessions
        if let hA = TroveLibraryHandle(path: libAURL.path, cacheDir: nil) {
            _ = hA.runAction(name: "import.files", params: ["paths": pathsA], dryRun: false, journalDir: nil)
            _ = hA.checkpoint(truncate: true)
        }
        if let hB = TroveLibraryHandle(path: libBURL.path, cacheDir: nil) {
            _ = hB.runAction(name: "import.files", params: ["paths": pathsB], dryRun: false, journalDir: nil)
            _ = hB.checkpoint(truncate: true)
        }

        let mgr = WorkspaceWindowManager.shared
        let sessionA = mgr.createSession().appState
        let sessionB = mgr.createSession().appState
        sessionA.isLiveUITestMode = true
        sessionB.isLiveUITestMode = true

        defer {
            FloatingMoodboardController.shared.close()
            mgr.closeSession(sessionA.windowSessionId)
            mgr.closeSession(sessionB.windowSessionId)
        }

        sessionA.openLibrary(path: libAURL.path)
        sessionB.openLibrary(path: libBURL.path)

        let bothOpened = await E2EProbeUtil.waitUntil(timeout: 6.0) {
            sessionA.libHandle != nil && !sessionA.isLoadingLibrary
                && sessionB.libHandle != nil && !sessionB.isLoadingLibrary
        }

        let isolatedSessionsOk = bothOpened
            && sessionA !== sessionB
            && sessionA.windowSessionId != sessionB.windowSessionId
            && !sessionA.isPrimaryWindowSession
            && !sessionB.isPrimaryWindowSession
            && sessionA.libHandle !== sessionB.libHandle
            && sessionA.aliveCount == 2
            && sessionB.aliveCount == 3
            && sessionA.ingestManager.activePort == 0
            && sessionB.ingestManager.activePort == 0

        // Independent selection test across parallel sessions
        sessionA.setSelection([0], primary: 0)
        let selectionIsolatedOk = sessionA.selectedItemIndices == [0] && sessionB.selectedItemIndices.isEmpty

        // Drive the same NSWindow close notification as a user. Calling
        // closeSession directly cannot catch a dropped lifecycle callback.
        let window = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: 160, height: 120),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: WindowSessionLifecycleBridge(appState: sessionA))
        window.contentView?.layoutSubtreeIfNeeded()
        let attached = await E2EProbeUtil.waitUntil(timeout: 3) { mgr.window(for: sessionA.windowSessionId) === window }
        try E2EProbeUtil.expect(attached, "failed to install window lifecycle bridge")
        window.close()
        let closeIsolationOk = sessionA.libHandle == nil
            && mgr.window(for: sessionA.windowSessionId) == nil
            && sessionA.mediaPipeline?.l0Store == nil
            && sessionA.mediaPipeline?.itemIdByIdx.isEmpty != false
            && mgr.sessions[sessionA.windowSessionId] == nil
            && sessionB.libHandle != nil
            && sessionB.aliveCount == 3

        // Moodboard polish: add items -> resize -> note -> rename -> delete extra board -> high-res Display P3 PNG export
        let bIds = sessionB.libHandle?.allItemIds() ?? []
        let addedCnt = sessionB.addItemIdsToMoodboard(Array(bIds.prefix(2)))
        let primaryBoardId = sessionB.activeMoodboardId ?? sessionB.extendedMeta.doc.moodboards.first?.id ?? ""
        let firstNodeId = sessionB.extendedMeta.doc.moodboards
            .first(where: { $0.id == primaryBoardId })?.items.first?.id ?? ""

        let resizedOk = !firstNodeId.isEmpty
            && sessionB.resizeMoodboardNode(boardId: primaryBoardId, nodeId: firstNodeId, width: 320, height: 260)
        let notedOk = !firstNodeId.isEmpty
            && sessionB.setMoodboardNodeNote(boardId: primaryBoardId, nodeId: firstNodeId, note: "Key Lighting Ref")
        let renamedOk = sessionB.renameMoodboard(boardId: primaryBoardId, newName: "Hero Lighting Board")

        let disposableBoard = MoodboardDoc(id: "mb_temp_del", name: "Disposable Board", items: [])
        sessionB.extendedMeta.upsertMoodboard(disposableBoard)
        let deletedOk = sessionB.deleteMoodboard(boardId: disposableBoard.id)
            && !sessionB.extendedMeta.doc.moodboards.contains(where: { $0.id == disposableBoard.id })

        let updatedBoard = sessionB.extendedMeta.doc.moodboards.first(where: { $0.id == primaryBoardId })
        let updatedNode = updatedBoard?.items.first(where: { $0.id == firstNodeId })
        let moodboardMutationsOk = addedCnt == 2
            && resizedOk && notedOk && renamedOk && deletedOk
            && updatedBoard?.name == "Hero Lighting Board"
            && updatedNode?.w == 320.0
            && updatedNode?.h == 260.0
            && updatedNode?.note == "Key Lighting Ref"

        // Export high-res PNG and verify header, pixel dimensions & Display P3 profile
        let exportURL = caseDir.appendingPathComponent("moodboard_export.png")
        var pngExportOk = false
        var exportedWidth = 0
        var exportedHeight = 0
        if let board = updatedBoard {
            let exported = MoodboardCanvasExporter.exportPNG(board: board, appState: sessionB, to: exportURL)
            if exported, let data = try? Data(contentsOf: exportURL), data.count > 64 {
                let magicOk = data[0] == 0x89 && data[1] == 0x50 && data[2] == 0x4E && data[3] == 0x47
                if let src = CGImageSourceCreateWithData(data as CFData, nil),
                   let img = CGImageSourceCreateImageAtIndex(src, 0, nil)
                {
                    exportedWidth = img.width
                    exportedHeight = img.height
                    pngExportOk = magicOk && img.width >= 300 && img.height >= 300
                }
            }
        }

        // Floating Light-PureRef NSPanel offscreen lifecycle (.prohibited activation policy safe)
        let floating = FloatingMoodboardController.shared
        floating.show(appState: sessionB, boardId: primaryBoardId, offscreenForTest: true)
        await E2EProbeUtil.pumpMainRunLoop(seconds: 0.05)

        let panelCreatedOk = floating.isVisible
            && floating.panel != nil
            && floating.panel?.level == .floating
            && (floating.panel?.collectionBehavior.contains(.canJoinAllSpaces) == true)
            && (floating.panel?.collectionBehavior.contains(.fullScreenAuxiliary) == true)

        floating.opacity = 0.10
        let clampedMinOk = abs(floating.opacity - 0.30) < 0.01 && abs((floating.panel?.alphaValue ?? 0) - 0.30) < 0.02
        floating.opacity = 0.72
        let opacityApplyOk = abs((floating.panel?.alphaValue ?? 0) - 0.72) < 0.02

        floating.isClickThroughLocked = true
        let lockOnOk = floating.panel?.ignoresMouseEvents == true
        floating.isClickThroughLocked = false
        let lockOffOk = floating.panel?.ignoresMouseEvents == false

        floating.isAlwaysOnTop = false
        let pinOffOk = floating.panel?.level == .normal
        floating.isAlwaysOnTop = true
        let pinOnOk = floating.panel?.level == .floating

        // Verify direct AppKit pasteboard drop of library item into floating board
        var floatingDropOk = true
        if let thirdId = bIds.dropFirst(2).first {
            let pb = NSPasteboard(name: NSPasteboard.Name("com.trove.verify.floating_drop.\(UUID().uuidString)"))
            pb.clearContents()
            let pbItem = NSPasteboardItem()
            pbItem.setString(thirdId, forType: FloatingMoodboardController.itemIdPasteboardType)
            if let idx = sessionB.itemIndex(forItemId: thirdId),
               let origPath = sessionB.libHandle?.originalPath(itemIdx: idx)
            {
                pbItem.setString(URL(fileURLWithPath: origPath).absoluteString, forType: .fileURL)
            }
            pb.writeObjects([pbItem])
            let accepted = floating.handlePasteboardDrop(pasteboard: pb, viewportLocation: CGPoint(x: 160, y: 140))
            let hasDroppedItem = sessionB.extendedMeta.doc.moodboards
                .first(where: { $0.id == primaryBoardId })?
                .items.contains(where: { $0.itemId == thirdId }) == true
            floatingDropOk = accepted && hasDroppedItem && sessionB.pendingInPlaceIngestDestination == nil
            pb.releaseGlobally()
        }

        floating.close()
        let panelClosedOk = !floating.isVisible && floating.panel == nil
        let floatingPanelOk = panelCreatedOk && clampedMinOk && opacityApplyOk && lockOnOk && lockOffOk && pinOffOk && pinOnOk && floatingDropOk && panelClosedOk

        // Moodboard drag & resize coordinate mapping regression guard (viewport space -> canvas space):
        // Prevents double-division by canvasScale (e.g. 3.57x drift at 28% zoom) and resize feedback loops.
        let dragMathZoomOut = MoodboardDragGeometry.canvasDelta(
            fromViewportTranslation: CGSize(width: 28, height: 14),
            canvasScale: 0.28
        )
        let dragMathZoomIn = MoodboardDragGeometry.canvasDelta(
            fromViewportTranslation: CGSize(width: 50, height: 25),
            canvasScale: 2.5
        )
        let dragMathClamp = MoodboardDragGeometry.canvasDelta(
            fromViewportTranslation: CGSize(width: 10, height: 5),
            canvasScale: 0.10
        )
        let resizeMathRot90 = MoodboardDragGeometry.localResizeDelta(
            fromViewportTranslation: CGSize(width: 0, height: 28),
            canvasScale: 0.28,
            nodeRotationDegrees: 90
        )
        let dragMathOk = abs(dragMathZoomOut.width - 100.0) < 0.01
            && abs(dragMathZoomOut.height - 50.0) < 0.01
            && abs(dragMathZoomIn.width - 20.0) < 0.01
            && abs(dragMathZoomIn.height - 10.0) < 0.01
            && abs(dragMathClamp.width - 40.0) < 0.01
            && abs(dragMathClamp.height - 20.0) < 0.01
            && abs(resizeMathRot90.width - 100.0) < 0.01
            && abs(resizeMathRot90.height) < 0.01

        let liveCardDragZoomOutOk = await verifyOffscreenMoodboardCardDrag(
            scale: 0.28,
            canvasOffset: CGSize(width: 120, height: 80),
            viewportDrag: CGSize(width: 28, height: 14),
            expectedCanvasDelta: CGSize(width: 100, height: 50)
        )
        let liveCardDragZoomInOk = await verifyOffscreenMoodboardCardDrag(
            scale: 2.0,
            canvasOffset: CGSize(width: 40, height: 30),
            viewportDrag: CGSize(width: 40, height: 20),
            expectedCanvasDelta: CGSize(width: 20, height: 10)
        )
        let liveCanvasDragOk = await verifyOffscreenMoodboardCanvasDrag(appState: sessionB, boardId: primaryBoardId)
        let moodboardDragMappingOk = dragMathOk && liveCardDragZoomOutOk && liveCardDragZoomInOk && liveCanvasDragOk

        // A session kept for background work must retain the live library.
        sessionB.shutdownSession(synchronousCheckpoint: false, keepIngestAlive: true)
        try E2EProbeUtil.expect(sessionB.libHandle != nil && sessionB.mediaPipeline?.itemIdByIdx.count == 3,
                                "background session lost its library binding")
        mgr.closeSession(sessionB.windowSessionId)
        let finalCleanupOk = sessionB.libHandle == nil && mgr.sessions[sessionB.windowSessionId] == nil

        // Regression guard: multiple SwiftUI WindowGroup `defaultValue` probes before mounting
        // followed by macOS window restoration with a stale saved UUID must still host `primaryAppState`
        // without allocating a blank 2nd AppState, and closing in menu-bar resident mode must reset
        // primary hosting so reopening reattaches to `primaryAppState`.
        let restoreMgr = WorkspaceWindowManager()
        restoreMgr.primaryAppState.isLiveUITestMode = true
        defer {
            restoreMgr.primaryAppState.keepMenuBarResident = false
            restoreMgr.shutdownAllSessionsForTermination()
        }
        let probeId1 = restoreMgr.claimInitialWindowSessionId()
        let probeId2 = restoreMgr.claimInitialWindowSessionId()
        let defaultValueIdempotentOk = (probeId1 == WorkspaceWindowManager.primaryWindowSessionId)
            && (probeId1 == restoreMgr.primarySessionId)
            && (probeId2 == restoreMgr.primarySessionId)
            && restoreMgr.sessions.count == 1

        let initialPrimaryHost = restoreMgr.session(for: probeId1)
        let restoredStaleId = UUID()
        let hostedState = restoreMgr.session(for: restoredStaleId)
        let hostedStateAgain = restoreMgr.session(for: restoredStaleId)
        restoreMgr.noteWindowActivated(sessionId: restoredStaleId)
        let restoredAdoptsPrimaryOk = (initialPrimaryHost === restoreMgr.primaryAppState)
            && (hostedState === restoreMgr.primaryAppState)
            && (hostedStateAgain === restoreMgr.primaryAppState)
            && (restoreMgr.activeSessionId == restoreMgr.primarySessionId)
            && (restoreMgr.activeAppState === restoreMgr.primaryAppState)
            && restoreMgr.sessions.count == 1

        let secondDefaultId = restoreMgr.claimInitialWindowSessionId()
        let secondDefaultLazyOk = (secondDefaultId != restoreMgr.primarySessionId)
            && restoreMgr.sessions.count == 1
        let secondExplicitState = restoreMgr.session(for: secondDefaultId)
        let secondExplicitDistinctOk = (secondExplicitState !== restoreMgr.primaryAppState)
            && !secondExplicitState.isPrimaryWindowSession
        restoreMgr.closeSession(secondDefaultId)

        restoreMgr.primaryAppState.keepMenuBarResident = true
        restoreMgr.closeSession(restoredStaleId)
        let reopenDefaultId = restoreMgr.claimInitialWindowSessionId()
        let reopenRestoredId = UUID()
        let rehostedState = restoreMgr.session(for: reopenRestoredId)
        let menuBarReopenPrimaryOk = (reopenDefaultId == restoreMgr.primarySessionId)
            && (rehostedState === restoreMgr.primaryAppState)
            && restoreMgr.sessions.count == 1

        let windowRestoreBindingOk = defaultValueIdempotentOk
            && restoredAdoptsPrimaryOk
            && secondDefaultLazyOk
            && secondExplicitDistinctOk
            && menuBarReopenPrimaryOk

        let passed = isolatedSessionsOk && selectionIsolatedOk && closeIsolationOk
            && moodboardMutationsOk && pngExportOk && floatingPanelOk && moodboardDragMappingOk && finalCleanupOk
            && windowRestoreBindingOk
        return ProbeCaseOutcome(
            passed: passed,
            detail: passed
                ? "Multi-window parallel .trovelib sessions (2 & 3 items, zero port collision, auto-checkpoint on close), idempotent defaultValue/restored-UUID primary binding, moodboard resize/note/rename/delete/drag-1:1(28%/100%/200%)/PNG(\(exportedWidth)x\(exportedHeight)), and floating PureRef NSPanel lifecycle verified"
                : "iso=\(isolatedSessionsOk) sel=\(selectionIsolatedOk) closeA=\(closeIsolationOk) mbMut=\(moodboardMutationsOk) png=\(pngExportOk)(\(exportedWidth)x\(exportedHeight)) panel=\(floatingPanelOk)(c=\(panelCreatedOk),min=\(clampedMinOk),op=\(opacityApplyOk),lk=\(lockOnOk && lockOffOk),pin=\(pinOffOk && pinOnOk),cl=\(panelClosedOk)) drag=\(moodboardDragMappingOk)(math=\(dragMathOk),card28=\(liveCardDragZoomOutOk),card200=\(liveCardDragZoomInOk),canvas=\(liveCanvasDragOk)) clean=\(finalCleanupOk) restore=\(windowRestoreBindingOk)(dv=\(defaultValueIdempotentOk),adopt=\(restoredAdoptsPrimaryOk),lazy=\(secondDefaultLazyOk),sec=\(secondExplicitDistinctOk),reopen=\(menuBarReopenPrimaryOk))",
            metrics: [
                "exported_png_width": exportedWidth,
                "exported_png_height": exportedHeight,
            ]
        )
    }
}

private final class MoodboardDragProbeWindow: NSWindow {
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

@MainActor
private func verifyOffscreenMoodboardCardDrag(
    scale: CGFloat,
    canvasOffset: CGSize,
    viewportDrag: CGSize,
    expectedCanvasDelta: CGSize
) async -> Bool {
    let winSize = CGSize(width: 800, height: 600)
    let startNode = MoodboardNode(
        id: "drag_probe_node",
        itemId: "",
        x: 100,
        y: 100,
        w: 200,
        h: 160,
        zIndex: 1,
        note: "Drag probe",
        kind: .note,
        title: "Probe"
    )
    var committedPos: CGPoint? = nil
    let root = ZStack(alignment: .topLeading) {
        Color.clear.frame(width: winSize.width, height: winSize.height)
        ZStack(alignment: .topLeading) {
            MoodboardNodeCardView(
                boardId: "probe_board",
                node: startNode,
                resolutionScale: scale,
                resolvedPaths: nil,
                isWritable: true,
                readOnlyReason: "",
                allowLightboxButton: false,
                dragCoordinateSpaceName: MoodboardCoordinateSpace.floatingViewport,
                liveScaleProvider: { scale },
                onBringToFront: {},
                onCommitPosition: { nx, ny in
                    committedPos = CGPoint(x: nx, y: ny)
                },
                onResizeCommit: { _, _ in },
                onSaveNote: { _ in },
                onRemove: {},
                onOpenLightbox: {},
                onJumpBackToBook: {},
                onShowReadOnlyToast: {}
            )
            .equatable()
        }
        .scaleEffect(scale, anchor: .topLeading)
        .offset(canvasOffset)
    }
    .coordinateSpace(name: MoodboardCoordinateSpace.floatingViewport)
    .frame(width: winSize.width, height: winSize.height)

    let win = MoodboardDragProbeWindow(
        contentRect: NSRect(x: -20000, y: -20000, width: winSize.width, height: winSize.height),
        styleMask: [.borderless],
        backing: .buffered,
        defer: false
    )
    win.isReleasedWhenClosed = false
    let hosting = NSHostingView(rootView: root)
    hosting.frame = NSRect(origin: .zero, size: winSize)
    win.contentView = hosting
    win.orderBack(nil)
    win.displayIfNeeded()
    hosting.layoutSubtreeIfNeeded()
    await E2EProbeUtil.pumpMainRunLoop(seconds: 0.05)

    let startViewportX = (CGFloat(startNode.x) + CGFloat(startNode.w) * 0.5) * scale + canvasOffset.width
    let startViewportY = (CGFloat(startNode.y) + CGFloat(startNode.h) * 0.5) * scale + canvasOffset.height
    let toWinPt: (CGFloat, CGFloat) -> NSPoint = { vx, vy in NSPoint(x: vx, y: winSize.height - vy) }

    let p0 = toWinPt(startViewportX, startViewportY)
    let p1 = toWinPt(startViewportX + viewportDrag.width * 0.5, startViewportY + viewportDrag.height * 0.5)
    let p2 = toWinPt(startViewportX + viewportDrag.width, startViewportY + viewportDrag.height)

    let t0 = ProcessInfo.processInfo.systemUptime
    if let down = NSEvent.mouseEvent(with: .leftMouseDown, location: p0, modifierFlags: [], timestamp: t0, windowNumber: win.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1),
       let drag1 = NSEvent.mouseEvent(with: .leftMouseDragged, location: p1, modifierFlags: [], timestamp: t0 + 0.02, windowNumber: win.windowNumber, context: nil, eventNumber: 2, clickCount: 1, pressure: 1),
       let drag2 = NSEvent.mouseEvent(with: .leftMouseDragged, location: p2, modifierFlags: [], timestamp: t0 + 0.04, windowNumber: win.windowNumber, context: nil, eventNumber: 3, clickCount: 1, pressure: 1),
       let up = NSEvent.mouseEvent(with: .leftMouseUp, location: p2, modifierFlags: [], timestamp: t0 + 0.06, windowNumber: win.windowNumber, context: nil, eventNumber: 4, clickCount: 1, pressure: 0)
    {
        win.sendEvent(down)
        await E2EProbeUtil.pumpMainRunLoop(seconds: 0.02)
        win.sendEvent(drag1)
        await E2EProbeUtil.pumpMainRunLoop(seconds: 0.02)
        win.sendEvent(drag2)
        await E2EProbeUtil.pumpMainRunLoop(seconds: 0.02)
        win.sendEvent(up)
        await E2EProbeUtil.pumpMainRunLoop(seconds: 0.03)
    }
    win.orderOut(nil)
    win.contentView = nil
    win.close()

    guard let pos = committedPos else { return false }
    let expectedX = startNode.x + Double(expectedCanvasDelta.width)
    let expectedY = startNode.y + Double(expectedCanvasDelta.height)
    return abs(Double(pos.x) - expectedX) < 0.5 && abs(Double(pos.y) - expectedY) < 0.5
}

@MainActor
private func verifyOffscreenMoodboardCanvasDrag(appState: AppState, boardId: String) async -> Bool {
    guard var board = appState.extendedMeta.doc.moodboards.first(where: { $0.id == boardId }) else { return false }
    let probeNodeId = "canvas_drag_probe"
    let startX = 140.0
    let startY = 180.0
    board.items = [
        MoodboardNode(
            id: probeNodeId,
            itemId: "",
            x: startX,
            y: startY,
            w: 220,
            h: 160,
            zIndex: 1,
            note: "Canvas drag probe",
            kind: .note,
            title: "Probe"
        ),
    ]
    _ = appState.extendedMeta.upsertMoodboard(board)
    appState.activeMoodboardId = boardId

    let winSize = CGSize(width: 800, height: 600)
    let win = MoodboardDragProbeWindow(
        contentRect: NSRect(x: -20000, y: -20000, width: winSize.width, height: winSize.height),
        styleMask: [.borderless],
        backing: .buffered,
        defer: false
    )
    win.isReleasedWhenClosed = false
    let hosting = NSHostingView(rootView: MoodboardCanvasView(appState: appState).frame(width: winSize.width, height: winSize.height))
    hosting.frame = NSRect(origin: .zero, size: winSize)
    win.contentView = hosting
    win.orderBack(nil)
    win.displayIfNeeded()
    hosting.layoutSubtreeIfNeeded()
    await E2EProbeUtil.pumpMainRunLoop(seconds: 0.06)

    func findMetalAtlasHost(in view: NSView) -> MetalAtlasHostView? {
        if let atlas = view as? MetalAtlasHostView { return atlas }
        for sub in view.subviews {
            if let found = findMetalAtlasHost(in: sub) { return found }
        }
        return nil
    }

    let p0: NSPoint
    let p1: NSPoint
    let p2: NSPoint
    let expectedDx: Double
    let expectedDy: Double
    if let atlas = findMetalAtlasHost(in: hosting) {
        let z = max(0.05, atlas.zoom)
        let localCenter = NSPoint(
            x: (startX + 110.0 - atlas.camX) * z,
            y: (startY + 80.0 - atlas.camY) * z
        )
        p0 = atlas.convert(localCenter, to: nil)
        p1 = atlas.convert(NSPoint(x: localCenter.x + 18.0, y: localCenter.y + 12.0), to: nil)
        p2 = atlas.convert(NSPoint(x: localCenter.x + 36.0, y: localCenter.y + 24.0), to: nil)
        expectedDx = 36.0 / z
        expectedDy = 24.0 / z
    } else {
        let startViewportX = CGFloat(startX + 110.0)
        let startViewportY = CGFloat(startY + 80.0)
        let toWinPt: (CGFloat, CGFloat) -> NSPoint = { vx, vy in NSPoint(x: vx, y: winSize.height - vy) }
        p0 = toWinPt(startViewportX, startViewportY)
        p1 = toWinPt(startViewportX + 18, startViewportY + 12)
        p2 = toWinPt(startViewportX + 36, startViewportY + 24)
        expectedDx = 36.0
        expectedDy = 24.0
    }
    let t0 = ProcessInfo.processInfo.systemUptime
    if let down = NSEvent.mouseEvent(with: .leftMouseDown, location: p0, modifierFlags: [], timestamp: t0, windowNumber: win.windowNumber, context: nil, eventNumber: 11, clickCount: 1, pressure: 1),
       let drag1 = NSEvent.mouseEvent(with: .leftMouseDragged, location: p1, modifierFlags: [], timestamp: t0 + 0.02, windowNumber: win.windowNumber, context: nil, eventNumber: 12, clickCount: 1, pressure: 1),
       let drag2 = NSEvent.mouseEvent(with: .leftMouseDragged, location: p2, modifierFlags: [], timestamp: t0 + 0.04, windowNumber: win.windowNumber, context: nil, eventNumber: 13, clickCount: 1, pressure: 1),
       let up = NSEvent.mouseEvent(with: .leftMouseUp, location: p2, modifierFlags: [], timestamp: t0 + 0.06, windowNumber: win.windowNumber, context: nil, eventNumber: 14, clickCount: 1, pressure: 0)
    {
        win.sendEvent(down)
        await E2EProbeUtil.pumpMainRunLoop(seconds: 0.02)
        win.sendEvent(drag1)
        await E2EProbeUtil.pumpMainRunLoop(seconds: 0.02)
        win.sendEvent(drag2)
        await E2EProbeUtil.pumpMainRunLoop(seconds: 0.02)
        win.sendEvent(up)
        await E2EProbeUtil.pumpMainRunLoop(seconds: 0.04)
    }
    win.orderOut(nil)
    win.contentView = nil
    win.close()

    guard let movedNode = appState.extendedMeta.doc.moodboards
        .first(where: { $0.id == boardId })?
        .items.first(where: { $0.id == probeNodeId })
    else { return false }
    return abs(movedNode.x - (startX + expectedDx)) < 0.5 && abs(movedNode.y - (startY + expectedDy)) < 0.5
}

// MARK: - Case 6: Out-of-Sight Long-Running Process Resilience (App Nap, Detached Controllers, Window-Close Survival)

@MainActor
private func runP1BackgroundOutOfSightResilience(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "p1", name: "p1_background_out_of_sight_resilience") {
        let caseDir = try E2EProbeUtil.makeTempDir("p1_bg_resilience", under: tempRoot)
        let sched = TroveBackgroundScheduler.shared
        sched.cancelAllTasks()

        // 1. Scheduler App Nap prevention, AI-only cancel isolation, leases & onOpenUI jump-back
        let initialIdleNapOff = !sched.isPreventingAppNap
        var aiCancelCalled = false
        var migrateCancelCalled = false
        var openUICalled = false

        sched.registerTask(
            id: "probe.bg.ai",
            kind: .semanticIndex,
            title: "Probe AI",
            detail: "1/10",
            total: 10,
            canCancel: true
        ) {
            aiCancelCalled = true
        }
        sched.registerTask(
            id: "probe.bg.migrate",
            kind: .libraryMigrate,
            title: "Probe Migrate",
            detail: "5/10",
            total: 10,
            canCancel: true,
            onOpenUI: {
                openUICalled = true
            }
        ) {
            migrateCancelCalled = true
        }

        let napEnabledForTasks = sched.isPreventingAppNap && sched.hasActiveTasks && sched.hasActiveAITasks
        sched.openTaskUI(id: "probe.bg.migrate")
        sched.cancelAllAITasks()
        let aiCancelIsolatedOk = aiCancelCalled && !migrateCancelCalled
            && sched.activeTasks.contains(where: { $0.id == "probe.bg.migrate" })
            && !sched.hasActiveAITasks
            && sched.isPreventingAppNap

        sched.finishTask(id: "probe.bg.migrate")
        let napReleasedAfterTasks = !sched.isPreventingAppNap

        sched.acquireBackgroundActivityLease(id: "probe.lease.1")
        let leaseNapOn = sched.isPreventingAppNap
        sched.releaseBackgroundActivityLease(id: "probe.lease.1")
        let leaseNapOff = !sched.isPreventingAppNap
        let schedulerOk = initialIdleNapOff && napEnabledForTasks && openUICalled
            && aiCancelIsolatedOk && napReleasedAfterTasks && leaseNapOn && leaseNapOff

        // 2. Detached LibraryOperationsController: Create `.trovelib` -> Import -> Detached Export + Duplicate Scan
        let appState = AppState(windowSessionId: UUID(), isPrimaryWindowSession: false)
        appState.isLiveUITestMode = true
        defer {
            appState.shutdownSession(synchronousCheckpoint: false, keepIngestAlive: false)
            sched.cancelAllTasks()
        }

        let createdParent = try E2EProbeUtil.makeTempDir("created_libs", under: caseDir)
        let seedsDir = try E2EProbeUtil.makeTempDir("bg_seeds", under: caseDir)
        let imgA = seedsDir.appendingPathComponent("alpha.png")
        let imgB = seedsDir.appendingPathComponent("beta.png")
        let imgADup = seedsDir.appendingPathComponent("alpha_dup.png")
        try E2EProbeUtil.expect(
            E2EProbeUtil.writeSyntheticImage(to: imgA, width: 64, height: 64, r: 90, g: 160, b: 220, type: .png)
                && E2EProbeUtil.writeSyntheticImage(to: imgB, width: 64, height: 64, r: 220, g: 95, b: 80, type: .png),
            "failed creating synthetic PNG fixtures"
        )
        try FileManager.default.copyItem(at: imgA, to: imgADup)

        appState.libraryOps.startCreateManagedLibrary(
            at: createdParent,
            name: "DetachedVault",
            openAfter: true,
            initialImportURLs: [imgA, imgB],
            appState: appState
        )
        let createDone = await E2EProbeUtil.waitUntil(timeout: 15.0) {
            !appState.libraryOps.isCreatingLibrary
                && appState.libraryOps.lastCreatedLibraryPath != nil
                && appState.libHandle != nil
                && !appState.importController.isImporting
                && appState.totalItems >= 2
        }
        let createdLibPath = appState.libraryOps.lastCreatedLibraryPath ?? ""
        let detachedCreateOk = createDone && !createdLibPath.isEmpty
            && FileManager.default.fileExists(atPath: createdLibPath)
            && appState.totalItems == 2

        // 3. Detached BackgroundExportController (no ExportSheet mounted)
        let exportOutDir = try E2EProbeUtil.makeTempDir("detached_export_out", under: caseDir)
        var allItemIds: [String] = []
        if let lib = appState.libHandle {
            for i in 0..<lib.itemCount {
                if let iid = lib.itemId(itemIdx: UInt32(i)) {
                    allItemIds.append(iid)
                }
            }
        }
        appState.exportController.startFileExport(
            params: BackgroundExportController.FileExportParams(
                outDir: exportOutDir,
                targetItemIds: allItemIds,
                explicitItemIds: nil,
                format: .original,
                maxEdge: nil,
                keepOriginalFormatOnResize: false,
                qualityPercent: 90,
                preserveFolders: false,
                filenameTemplate: "{name}",
                stripEXIF: false,
                stripGPS: false,
                stripAIPrompt: false,
                privacyPolicy: .undecided,
                colorProfile: .preserve,
                overwriteExisting: true,
                applePhotosVersion: .edited
            ),
            appState: appState
        )
        let exportDone = await E2EProbeUtil.waitUntil(timeout: 15.0) {
            !appState.exportController.isExporting && appState.exportController.exportResult != nil
        }
        let detachedExportOk = exportDone
            && (appState.exportController.exportResult?.exportedCount ?? 0) == 2

        // 4. Detached DuplicateScanController (import an explicit duplicate with skipDuplicates: false, then scan detached)
        _ = await appState.importController.importURLs(
            [imgADup],
            appState: appState,
            preserveFolderStructure: false,
            skipDuplicates: false,
            showToastOnComplete: false
        )
        appState.duplicateController.mode = .exact
        appState.duplicateController.startScan(appState: appState)
        let dupScanDone = await E2EProbeUtil.waitUntil(timeout: 15.0) {
            !appState.duplicateController.isScanning && appState.duplicateController.scanResult != nil
        }
        let detachedDupOk = dupScanDone
            && (appState.duplicateController.scanResult?.groups.count ?? 0) >= 1

        // 5. Detached In-Place Folder Mount while an existing `.trovelib` is open (non-blocking)
        let inPlaceDir = try E2EProbeUtil.makeTempDir("detached_inplace", under: caseDir)
        let ipImg = inPlaceDir.appendingPathComponent("photo_01.png")
        try E2EProbeUtil.expect(
            E2EProbeUtil.writeSyntheticImage(to: ipImg, width: 48, height: 48, r: 210, g: 120, b: 60, type: .png),
            "failed creating in-place fixture"
        )
        appState.libraryOps.startMountInPlaceFolder(
            path: inPlaceDir.path,
            name: "DetachedMount",
            ignoreGlobs: InPlaceMountOptions.defaultIgnoreGlobs,
            appState: appState
        )
        let mountDone = await E2EProbeUtil.waitUntil(timeout: 15.0) {
            !appState.libraryOps.isMountingInPlace && appState.libraryOps.lastMountInPlaceResult != nil
        }
        let detachedMountOk = mountDone
            && (appState.libraryOps.lastMountInPlaceResult?.itemCount ?? 0) == 1
            && appState.libraryKind == .inPlaceFolder

        // 6. Detached Eagle Migration via LibraryOperationsController (no wizard sheet mounted)
        let eagleSrc = caseDir.appendingPathComponent("SourceLegacy.library", isDirectory: true)
        try E2EProbeUtil.createEmptyEagleLibrary(at: eagleSrc)
        let eagleDestParent = try E2EProbeUtil.makeTempDir("eagle_migrated_out", under: caseDir)
        let eagleDestURL = eagleDestParent.appendingPathComponent("MigratedDetached.trovelib", isDirectory: true)
        appState.libraryOps.startEagleMigration(
            sourcePath: eagleSrc.path,
            destinationParentDir: eagleDestParent,
            destinationURL: eagleDestURL,
            options: MigrationStartOptions(fileMode: .copy, migrateAICache: false, verifySHA256: false, dryRun: false),
            appState: appState
        )
        let migrateDone = await E2EProbeUtil.waitUntil(timeout: 15.0) {
            !appState.libraryOps.isMigratingEagle && (appState.libraryOps.eagleMigrateSnapshot?.isDone == true)
        }
        let detachedMigrateOk = migrateDone
            && (appState.libraryOps.eagleMigrateSnapshot?.succeeded == true)
            && FileManager.default.fileExists(atPath: eagleDestURL.path)

        // 7. Window-Close Survival when a background task is active vs immediate teardown when idle
        let winMgr = WorkspaceWindowManager()
        defer {
            sched.finishTask(id: "probe.win.survive")
            winMgr.shutdownAllSessionsForTermination()
        }
        let primary = winMgr.primaryAppState
        primary.isLiveUITestMode = false
        primary.openLibrary(path: createdLibPath)
        let reopenedPrimary = await E2EProbeUtil.waitUntil(timeout: 15.0) {
            primary.libHandle != nil && !primary.isLoadingLibrary
        }
        primary.isLoadingLibrary = true
        let hasTaskWhileOpen = winMgr.hasAnyActiveLongRunningTasks
        winMgr.closeSession(winMgr.primarySessionId)
        let survivedWindowCloseOk = reopenedPrimary && hasTaskWhileOpen && primary.libHandle != nil

        primary.isLoadingLibrary = false
        primary.keepMenuBarResident = false
        winMgr.closeSession(winMgr.primarySessionId)
        let cleanedWhenIdleOk = primary.libHandle == nil

        let allTasksFinishedCleanly = !sched.isPreventingAppNap && sched.activeTasks.isEmpty

        let passed = schedulerOk && detachedCreateOk && detachedExportOk && detachedDupOk
            && detachedMountOk && detachedMigrateOk && survivedWindowCloseOk
            && cleanedWhenIdleOk && allTasksFinishedCleanly

        return ProbeCaseOutcome(
            passed: passed,
            detail: passed
                ? "App Nap prevention + AI-only cancel isolation + detached Create/Export(2)/Duplicates/InPlaceMount(1)/EagleMigrate + window-close background survival & idle teardown all verified"
                : "sched=\(schedulerOk)(init=\(initialIdleNapOff),nap=\(napEnabledForTasks),openUI=\(openUICalled),aiIso=\(aiCancelIsolatedOk),rel=\(napReleasedAfterTasks),lease=\(leaseNapOn && leaseNapOff)) create=\(detachedCreateOk) export=\(detachedExportOk) dup=\(detachedDupOk) mount=\(detachedMountOk) migrate=\(detachedMigrateOk) winSurvive=\(survivedWindowCloseOk) idleClean=\(cleanedWhenIdleOk) allClean=\(allTasksFinishedCleanly)",
            metrics: [
                "exported_count": appState.exportController.exportResult?.exportedCount ?? 0,
                "duplicate_groups": appState.duplicateController.scanResult?.groups.count ?? 0,
            ]
        )
    }
}

// MARK: - P1 Probe Local Helpers

private func p1WriteSyntheticMultiPagePDF(to url: URL, pages: [String]) -> Bool {
    var mediaBox = CGRect(x: 0, y: 0, width: 612, height: 792)
    guard let ctx = CGContext(url as CFURL, mediaBox: &mediaBox, nil) else { return false }

    let font = CTFontCreateWithName("Helvetica" as CFString, 22, nil)
    for pageText in pages {
        ctx.beginPDFPage(nil)
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(mediaBox)

        let attrs: [CFString: Any] = [
            kCTFontAttributeName: font,
            kCTForegroundColorAttributeName: CGColor(red: 0.1, green: 0.1, blue: 0.1, alpha: 1),
        ]
        let attrStr = CFAttributedStringCreate(nil, pageText as CFString, attrs as CFDictionary)!
        let framesetter = CTFramesetterCreateWithAttributedString(attrStr)
        let textRect = CGRect(x: 48, y: 520, width: 516, height: 200)
        let path = CGPath(rect: textRect, transform: nil)
        let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: 0), path, nil)
        CTFrameDraw(frame, ctx)
        ctx.endPDFPage()
    }
    ctx.closePDF()
    return FileManager.default.fileExists(atPath: url.path)
}
#endif
