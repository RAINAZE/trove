import AppKit
import CTroveFFI
import Foundation

func verifyCurrentProcessRssMb() -> Double {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let kr: kern_return_t = withUnsafeMutablePointer(to: &info) { ptr in
        ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
        }
    }
    if kr == KERN_SUCCESS {
        return Double(info.phys_footprint) / (1024.0 * 1024.0)
    }
    return 0.0
}

func verifyPercentile(_ sorted: [Double], _ p: Double) -> Double {
    guard !sorted.isEmpty else { return 0.0 }
    let idx = min(sorted.count - 1, max(0, Int(Double(sorted.count - 1) * p)))
    return (sorted[idx] * 1000.0).rounded() / 1000.0
}

let args = CommandLine.arguments

private func parseCLIOption(_ args: [String], flag: String) -> (present: Bool, value: String?) {
    let prefix = "\(flag)="
    var i = 1
    while i < args.count {
        let a = args[i]
        if a == flag {
            if i + 1 < args.count && !args[i + 1].hasPrefix("-") {
                return (true, args[i + 1])
            }
            return (true, nil)
        }
        if a.hasPrefix(prefix) {
            return (true, String(a.dropFirst(prefix.count)))
        }
        i += 1
    }
    return (false, nil)
}

private func parseCLIOptionValues(_ args: [String], flag: String) -> (present: Bool, values: [String]) {
    let prefix = "\(flag)="
    var present = false
    var values: [String] = []
    var i = 1
    while i < args.count {
        let a = args[i]
        if a == flag {
            present = true
            if i + 1 < args.count && !args[i + 1].hasPrefix("-") {
                values.append(args[i + 1])
                i += 2
                continue
            }
        } else if a.hasPrefix(prefix) {
            present = true
            values.append(String(a.dropFirst(prefix.count)))
        }
        i += 1
    }
    return (present, values)
}

if args.dropFirst().contains("--mcp") {
    let code: Int32 = CommandLine.unsafeArgv.withMemoryRebound(
        to: UnsafePointer<CChar>?.self,
        capacity: Int(CommandLine.argc)
    ) { argvPtr in
        trove_mcp_run_stdio(CommandLine.argc, argvPtr)
    }
    exit(code)
}

if args.contains("--help") || args.contains("-h") {
    let usage = """
    TroveVerify — Verification & Stress Probe Harness for TroveMac Native

    Usage:
      TroveVerify --mcp [--lib PATH] [--allow-write] [--state-dir PATH] [--gui-url URL]
      TroveVerify --e2e-suite [--suite all|core|fast|assets|storage|import|clipboard|ingest|watch|p01|actions|media|v08|p1|icloud|v09_base|p1_visual_font|p2_motion_audio|p3_spatial_tools|p4_text_web_archive|v095|v100_s1|v100_s2|v100_s3|v100_s4|v100_zoom|five_bugs|repetitive_ux] [--case SUBSTR] [--out PATH] [--image-ocr]
      TroveVerify --five-bugs-regression [--out PATH]
      TroveVerify --workspace [--out DIR] [--large-face-fixture]
      TroveVerify --work-records [--out PATH]
      TroveVerify --repetitive-ux [--out PATH]
      TroveVerify --zoom-branch-audit [--scenario ID1,ID2,...] [--out DIR_OR_JSON] [--filmstrip LIB_PATH]
      TroveVerify --scheduler-policy
      TroveVerify --local-models [--face-only | --install-staged-wemm]  (synthetic media)
      TroveVerify --visual-matrix [--surfaces wall,toolbar_search,sidebar_inspector,settings,view_options,control_click_menus,people] [--out DIR]
      TroveVerify --scale-500k-stress [--items N] [--profile-wall] [--out PATH]
      TroveVerify --live-ui-test --day0 [OUT_DIR]
      TroveVerify --live-ui-test <LIB_PATH> [OUT_DIR] [--workspace-cycles N] [--measure-close] [--trace-frames]

    Suite groups:
      all     All 22 suites
      core    storage,actions,v09_base,icloud (daily core regression)
      fast    v09_base,p1_visual_font,p2_motion_audio,p4_text_web_archive,actions (fast smoke)
      assets  v09_base,p1_visual_font,p2_motion_audio,p3_spatial_tools,p4_text_web_archive
    """
    print(usage)
    exit(0)
}

if args.contains("--zoom-branch-audit") {
    let outOpt = parseCLIOption(args, flag: "--out")
    let outDir = outOpt.value
    let filmstripOpt = parseCLIOption(args, flag: "--filmstrip")
    let filmstripLib = filmstripOpt.value
    let scenarioOpt = parseCLIOptionValues(args, flag: "--scenario")
    var scenarioFilters: [String]? = nil
    if scenarioOpt.present {
        let parsed = scenarioOpt.values
            .flatMap { $0.split(separator: ",") }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if parsed.isEmpty {
            fputs("[TroveVerify --zoom-branch-audit] --scenario requires a non-empty comma-separated list of scenario IDs (e.g. --scenario B1.1,B3.3,B4.4,B4.5,B5.3,B5.4)\n", stderr)
            exit(2)
        }
        scenarioFilters = parsed
    }
    let sema = DispatchSemaphore(value: 0)
    var code: Int32 = 0
    Task { @MainActor in
        if let filmstripLib {
            code = await runZoomFilmstripCLI(libPath: filmstripLib, outDir: outDir ?? "/tmp/trove_zoom_filmstrip")
        } else {
            code = await runZoomBranchAuditCLI(outDir: outDir, scenarioFilters: scenarioFilters)
        }
        sema.signal()
    }
    while sema.wait(timeout: .now() + 0.005) == .timedOut {
        RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.005))
    }
    exit(code)
}

if args.contains("--scheduler-policy") {
    do {
        try MainActor.assumeIsolated { try verifyComputePacing() }
        exit(0)
    } catch {
        fputs("[TroveVerify --scheduler-policy] \(error)\n", stderr)
        exit(1)
    }
}

if args.contains("--local-models") {
    do {
        try verifyLocalModels(
            faceOnly: args.contains("--face-only"),
            installStagedWeMM: args.contains("--install-staged-wemm")
        )
        exit(0)
    } catch {
        fputs("[TroveVerify --local-models] \(error)\n", stderr)
        exit(1)
    }
}

if args.contains("--visual-matrix") {
    let outDir = parseCLIOption(args, flag: "--out").value
    let surfacesOpt = parseCLIOptionValues(args, flag: "--surfaces")
    var surfaceFilters: [String]? = nil
    if surfacesOpt.present {
        let parsed = surfacesOpt.values
            .flatMap { $0.split(separator: ",") }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if parsed.isEmpty {
            fputs("[TroveVerify --visual-matrix] --surfaces requires a non-empty comma-separated list (e.g. --surfaces \(VisualMatrixSurface.canonicalListText))\n", stderr)
            exit(2)
        }
        surfaceFilters = parsed
    }
    let sema = DispatchSemaphore(value: 0)
    var code: Int32 = 0
    Task { @MainActor in
        code = await runVisualMatrixCLI(surfacesFilter: surfaceFilters, outDir: outDir)
        sema.signal()
    }
    while sema.wait(timeout: .now() + 0.005) == .timedOut {
        RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.005))
    }
    exit(code)
}

if args.contains("--five-bugs-regression") {
    var outPath: String? = nil
    if let oIdx = args.firstIndex(of: "--out"), oIdx + 1 < args.count {
        outPath = args[oIdx + 1]
    }
    let sema = DispatchSemaphore(value: 0)
    var code: Int32 = 0
    Task { @MainActor in
        code = await runFiveBugsRegressionCLI(outPath: outPath)
        sema.signal()
    }
    while sema.wait(timeout: .now() + 0.005) == .timedOut {
        RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.005))
    }
    exit(code)
}

if args.contains("--work-records") {
    exit(runWorkRecordScaleProbe(outPath: parseCLIOption(args, flag: "--out").value))
}

if args.contains("--workspace") {
    let sema = DispatchSemaphore(value: 0)
    var code: Int32 = 0
    Task { @MainActor in
        code = await runWorkspaceProbe(outPath: parseCLIOption(args, flag: "--out").value)
        sema.signal()
    }
    while sema.wait(timeout: .now() + 0.005) == .timedOut {
        RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.005))
    }
    exit(code)
}

if args.contains("--repetitive-ux") {
    let outPath = parseCLIOption(args, flag: "--out").value
    let sema = DispatchSemaphore(value: 0)
    var code: Int32 = 0
    Task { @MainActor in
        code = await runRepetitiveUXCLI(outPath: outPath)
        sema.signal()
    }
    while sema.wait(timeout: .now() + 0.005) == .timedOut {
        RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.005))
    }
    exit(code)
}

if args.contains("--scale-500k-stress") {
    var itemCount = 500_000
    if let rawItems = parseCLIOption(args, flag: "--items").value, let v = Int(rawItems), v > 0 {
        itemCount = v
    }
    let outPath = parseCLIOption(args, flag: "--out").value
    exit(runScale500kStressProbe(itemCount: itemCount, outPath: outPath, profileWall: args.contains("--profile-wall")))
}

if args.contains("--e2e-suite") {
    let suiteSpec = parseCLIOption(args, flag: "--suite").value ?? "all"
    let outPath = parseCLIOption(args, flag: "--out").value
    let caseOpt = parseCLIOptionValues(args, flag: "--case")
    var caseFilter: String? = nil
    if caseOpt.present {
        let joinedTokens = caseOpt.values
            .flatMap { $0.split(separator: ",") }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if joinedTokens.isEmpty {
            fputs("[TroveVerify --e2e-suite] --case requires a non-empty case name substring\n", stderr)
            exit(2)
        }
        caseFilter = joinedTokens.joined(separator: ",")
    }

    let validOrder = [
        "storage", "import", "clipboard", "ingest", "watch", "p01", "actions", "media",
        "v08", "p1", "icloud", "v09_base", "p1_visual_font", "p2_motion_audio",
        "p3_spatial_tools", "p4_text_web_archive", "v095", "v100_s1", "v100_s2", "v100_s3", "v100_s4", "v100_zoom", "five_bugs", "repetitive_ux",
    ]
    let groupAliases: [String: [String]] = [
        "all": validOrder,
        "core": ["storage", "actions", "v09_base", "icloud"],
        "fast": ["v09_base", "p1_visual_font", "p2_motion_audio", "p4_text_web_archive", "actions"],
        "assets": ["v09_base", "p1_visual_font", "p2_motion_audio", "p3_spatial_tools", "p4_text_web_archive"],
    ]
    let validSet = Set(validOrder)
    let rawParts = suiteSpec
        .split(separator: ",")
        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        .filter { !$0.isEmpty }

    var selectedSuites: [String] = []
    if rawParts.isEmpty {
        selectedSuites = validOrder
    } else {
        for part in rawParts {
            if let expanded = groupAliases[part] {
                for s in expanded where !selectedSuites.contains(s) {
                    selectedSuites.append(s)
                }
                continue
            }
            guard validSet.contains(part) else {
                fputs("[TroveVerify --e2e-suite] unknown suite '\(part)'; expected all|core|fast|assets|\(validOrder.joined(separator: "|"))\n", stderr)
                exit(2)
            }
            if !selectedSuites.contains(part) {
                selectedSuites.append(part)
            }
        }
    }

    let e2eRoot = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        .appendingPathComponent("trove_e2e_\(ProcessInfo.processInfo.processIdentifier)_\(UUID().uuidString.prefix(8))", isDirectory: true)
    let isolatedStateDir = e2eRoot.appendingPathComponent("state", isDirectory: true)
    try? FileManager.default.createDirectory(at: isolatedStateDir, withIntermediateDirectories: true)
    setenv("TROVE_STATE_DIR", isolatedStateDir.path, 1)

    MainActor.assumeIsolated {
        E2EProbeUtil.ensureHeadlessAppKit()
        E2EProbeUtil.caseFilter = caseFilter
    }

    Task { @MainActor in
        defer { E2EProbeUtil.caseFilter = nil }
        let tAll = CFAbsoluteTimeGetCurrent()
        var allCases: [E2ECaseResult] = []
        for suite in selectedSuites {
            switch suite {
            case "storage":
                allCases.append(contentsOf: await runStorageLifecycleProbeSuite(tempRoot: e2eRoot))
            case "import":
                allCases.append(contentsOf: await runImportProbeSuite(tempRoot: e2eRoot))
            case "clipboard":
                allCases.append(contentsOf: await runClipboardProbeSuite(tempRoot: e2eRoot))
            case "ingest":
                allCases.append(contentsOf: await runIngestProbeSuite(tempRoot: e2eRoot))
            case "watch":
                allCases.append(contentsOf: await runWatchProbeSuite(tempRoot: e2eRoot))
            case "p01":
                allCases.append(contentsOf: await runP01RegressionSuite(tempRoot: e2eRoot))
            case "actions":
                allCases.append(contentsOf: await runBatchActionsProbeSuite(tempRoot: e2eRoot))
            case "media":
                allCases.append(contentsOf: await LightboxMediaProbe.run(tempRoot: e2eRoot))
            case "v08":
                allCases.append(contentsOf: await runV08RegressionSuite(tempRoot: e2eRoot))
            case "p1":
                allCases.append(contentsOf: await runP1CapabilitiesProbeSuite(tempRoot: e2eRoot))
            case "icloud":
                allCases.append(contentsOf: await runICloudSyncProbeSuite(tempRoot: e2eRoot))
            case "v09_base":
                allCases.append(contentsOf: await runV09TaxonomyBaseProbeSuite(tempRoot: e2eRoot))
            case "p1_visual_font":
                allCases.append(contentsOf: await runV09VisualFontProbeSuite(tempRoot: e2eRoot))
            case "p2_motion_audio":
                allCases.append(contentsOf: await runV09MotionAudioProbeSuite(tempRoot: e2eRoot))
            case "p3_spatial_tools":
                allCases.append(contentsOf: await runV09SpatialToolsProbeSuite(tempRoot: e2eRoot))
            case "p4_text_web_archive":
                allCases.append(contentsOf: await runV09TextWebArchiveProbeSuite(tempRoot: e2eRoot))
            case "v095":
                allCases.append(contentsOf: await runV095RegressionSuite(tempRoot: e2eRoot))
            case "v100_s1":
                allCases.append(contentsOf: await runV100Stage1RegressionSuite(tempRoot: e2eRoot))
            case "v100_s2":
                allCases.append(contentsOf: await runV100Stage2RegressionSuite(tempRoot: e2eRoot))
            case "v100_s3":
                allCases.append(contentsOf: await runV100Stage3RegressionSuite(tempRoot: e2eRoot))
            case "v100_s4":
                allCases.append(contentsOf: await runV100Stage4HardeningSuite(tempRoot: e2eRoot))
            case "v100_zoom":
                allCases.append(contentsOf: await runV100ZoomProbeSuite(tempRoot: e2eRoot))
            case "five_bugs":
                allCases.append(contentsOf: await runFiveBugsRegressionSuite(tempRoot: e2eRoot))
            case "repetitive_ux":
                allCases.append(contentsOf: await runRepetitiveUXProbeSuite(tempRoot: e2eRoot))
            default:
                break
            }
        }
        let totalMs = (CFAbsoluteTimeGetCurrent() - tAll) * 1000.0
        let executedCases = allCases.filter { !$0.skipped }
        let skippedCount = allCases.count - executedCases.count
        let passedCount = executedCases.filter(\.passed).count
        let failedCount = executedCases.count - passedCount
        let matchedZero = (caseFilter != nil) && executedCases.isEmpty
        let allPassed = !executedCases.isEmpty && failedCount == 0

        var report: [String: Any] = [
            "passed": allPassed,
            "suites": selectedSuites,
            "total": executedCases.count,
            "passed_count": passedCount,
            "failed_count": failedCount,
            "total_duration_ms": (totalMs * 1000.0).rounded() / 1000.0,
            "cases": executedCases.map { $0.toDict() },
        ]
        if let caseFilter {
            report["case_filter"] = caseFilter
            report["matched_count"] = executedCases.count
            report["skipped_count"] = skippedCount
        }
        if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) {
            if let outPath, !outPath.isEmpty {
                let outURL = URL(fileURLWithPath: outPath)
                try? FileManager.default.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? data.write(to: outURL, options: .atomic)
            }
            if let text = String(data: data, encoding: .utf8) {
                print(text)
            }
        }
        if matchedZero {
            fputs("[TroveVerify --e2e-suite] --case filter '\(caseFilter ?? "")' matched 0 cases across suites [\(selectedSuites.joined(separator: ","))] (skipped \(skippedCount) cases)\n", stderr)
            try? FileManager.default.removeItem(at: e2eRoot)
            exit(2)
        }
        if !allPassed {
            for c in executedCases where !c.passed {
                fputs("[FAIL] \(c.suite)/\(c.name): \(c.detail)\n", stderr)
            }
        }
        try? FileManager.default.removeItem(at: e2eRoot)
        exit(allPassed ? 0 : 1)
    }
    let keepAlive = Timer(timeInterval: 3600, repeats: true) { _ in }
    RunLoop.main.add(keepAlive, forMode: .common)
    RunLoop.main.run()
    exit(1)
}

if let idx = args.firstIndex(of: "--record-showcase") {
    let demosDir: String = (idx + 1 < args.count) ? args[idx + 1] : "work/demos"
    let outDir: String = (idx + 2 < args.count) ? args[idx + 2] : "work/demos/_reel_clips"
    let firstLib = URL(fileURLWithPath: demosDir).appendingPathComponent("01_BrandDesignSystem.trovelib").path
    MainActor.assumeIsolated {
        TroveAppDelegate.initialArgLib = firstLib
        TroveAppDelegate.liveUITestOutDir = outDir
        TroveAppDelegate.liveUITestRunner = { dir, st in
            Task { @MainActor in
                await runShowcaseReelRecorder(demosDir: demosDir, outDir: dir, appState: st)
            }
        }
    }
    TroveNativeApp.main()
    exit(0)
}

if let idx = args.firstIndex(of: "--live-ui-test") {
    let envOutDir = ProcessInfo.processInfo.environment["TROVE_LIVE_UI_OUT_DIR"]?
        .trimmingCharacters(in: .whitespacesAndNewlines)

    if let day0Idx = args.firstIndex(of: "--day0") {
        let outDir: String = {
            if day0Idx + 1 < args.count && !args[day0Idx + 1].hasPrefix("-") {
                return args[day0Idx + 1]
            }
            if let envOutDir, !envOutDir.isEmpty {
                return envOutDir
            }
            return URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("trove_day0_ui").path
        }()
        let isolatedStateDir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("trove_day0_state_\(ProcessInfo.processInfo.processIdentifier)_\(UUID().uuidString.prefix(8))", isDirectory: true)
        try? FileManager.default.createDirectory(at: isolatedStateDir, withIntermediateDirectories: true)
        setenv("TROVE_STATE_DIR", isolatedStateDir.path, 1)
        unsetenv("EAGLE_REAL_LIB")

        MainActor.assumeIsolated {
            TroveAppDelegate.initialArgLib = nil
            TroveAppDelegate.liveUITestOutDir = outDir
            TroveAppDelegate.liveUITestRunner = { dir, st in
                Task { @MainActor in
                    await runDay0LiveUITest(outDir: dir, appState: st, isolatedStateDir: isolatedStateDir)
                }
            }
        }
        TroveNativeApp.main()
        exit(0)
    }

    let repeatOption = parseCLIOption(args, flag: "--workspace-cycles")
    guard let cycles = Int(repeatOption.present ? (repeatOption.value ?? "") : "1"), cycles > 0 else {
        fputs("--workspace-cycles requires a positive integer\n", stderr)
        exit(2)
    }
    let libPath: String = (idx + 1 < args.count) ? args[idx + 1] : "-"
    let outDir: String = (idx + 2 < args.count && !args[idx + 2].hasPrefix("-"))
        ? args[idx + 2]
        : ((envOutDir != nil && !envOutDir!.isEmpty)
            ? envOutDir!
            : URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("trove_live_ui_test").path)
    MainActor.assumeIsolated {
        TroveAppDelegate.initialArgLib = libPath
        TroveAppDelegate.liveUITestOutDir = outDir
        TroveAppDelegate.liveUITestRunner = { dir, st in
            Task { @MainActor in
                await runLiveUITest(outDir: dir, appState: st, workspaceCycles: cycles)
            }
        }
    }
    TroveNativeApp.main()
    exit(0)
}

let argLib = args.dropFirst().first { !$0.hasPrefix("-") && AppState.detectLibraryKind($0) != nil }
MainActor.assumeIsolated {
    TroveAppDelegate.initialArgLib = argLib
}
TroveNativeApp.main()
